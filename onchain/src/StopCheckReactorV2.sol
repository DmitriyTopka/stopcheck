// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {SomniaEventHandler} from "@somnia-chain/reactivity-contracts/contracts/SomniaEventHandler.sol";
import {SomniaExtensions} from "@somnia-chain/reactivity-contracts/contracts/interfaces/SomniaExtensions.sol";
import {IMarginBank, IPerpPool} from "./StopCheckReactor.sol";

/// @title StopCheckReactorV2
/// @notice One shared StopCheck gap keeper for every trader, as a Somnia Reactivity handler.
///
/// Changes from StopCheckReactor, after the judges' review:
/// 1. Shared, opt in without deploying. The admin subscribes once per market to the stop
///    registry's LinkedOrderCancelled with no owner filter. A trader joins by calling
///    register() from their own address with a small gas deposit, and by granting this
///    contract placeOrderFor on the pools they trade. Nobody can register someone else.
/// 2. Retry. After the reduce IOC the contract reads the position again. If anything is
///    still open (a partial fill, or the order failed), it books a Schedule callback a few
///    seconds later and tries again, up to MAX_ATTEMPTS in all. A retry only reduces what
///    was left: if the position grew or changed side in between, that is a new trade and
///    the retry is dropped. PositionUpdated alone would not do: when an IOC fails, the
///    position does not change and no event comes, so the timer is what makes it safe.
///
/// What it still never does: open, add, or flip. Every order is on the opposite side of
/// the live position and at most its size. It holds no trader funds beyond the gas
/// deposits, which only their owner can take back; the admin can only withdraw the rest.
///
/// Trust and cost, stated plainly. The chain charges callback gas to this contract's
/// balance, including callbacks for stops of owners who never registered (they return at
/// once, but they are not free). The admin's part of the balance pays for that, and the
/// per-attempt fee covers the closes. Trader deposits sit in the same balance, so the
/// contract guards them itself: every stop callback first checks that the balance is at
/// least gasFloor() (all deposits, the 32 SOMI/STT reserve and GAS_BUFFER). If it is not,
/// the contract stops watching that market on its own and emits GasLow, so stops nobody
/// pays for can never eat into deposits; the admin tops up and calls watch() again. The admin also pairs each stop registry with
/// its pool in watch(); a trader's grant is per pool, so a wrong pairing can only act on a
/// pool the trader granted, and only to reduce.
contract StopCheckReactorV2 is SomniaEventHandler {
    /// LinkedOrderCancelled(uint128 indexed cancelledOrderId, uint128 indexed triggeredOrderId,
    ///                      address indexed owner, uint256 somiCredited)
    bytes32 public constant LINKED_ORDER_CANCELLED = keccak256("LinkedOrderCancelled(uint128,uint128,address,uint256)");
    /// Schedule(uint256 indexed timestampMillis), emitted by the Reactivity precompile.
    bytes32 public constant SCHEDULE = keccak256("Schedule(uint256)");
    address public constant PRECOMPILE = SomniaExtensions.SOMNIA_REACTIVITY_PRECOMPILE_ADDRESS;

    uint8 public constant ORDER_TYPE_IOC = 2;
    uint256 public constant BPS = 10_000;
    /// A trader may allow at most 10% past the mark.
    uint16 public constant MAX_SLIPPAGE_BPS = 1_000;
    /// The first close plus two retries.
    uint8 public constant MAX_ATTEMPTS = 3;
    /// Retries booked for the same millisecond; more move to the next one, so one callback stays bounded.
    uint256 public constant MAX_JOBS_PER_SLOT = 4;
    /// Gas kept back from the order for the second read and the Schedule booking. Worst
    /// case: the precompile's subscribe (about 210k by its own docs), five fresh storage
    /// slots for the job and the pending retry (about 110k), the read, the event and the
    /// self-call, about 360k; 700k leaves room for gas prices of storage to change.
    uint256 public constant AFTER_SEND_GAS = 700_000;
    /// Gas for the loop and bookkeeping of one retry callback, on top of the jobs.
    uint256 public constant SLOT_OVERHEAD_GAS = 300_000;
    /// Kept above deposits and the subscription reserve to pay for callbacks already on
    /// their way when the floor is reached. Somnia gas is cheap; 1 SOMI/STT covers
    /// thousands of early-return callbacks.
    uint256 public constant GAS_BUFFER = 1 ether;

    uint8 public constant DROP_NEW_TRADE = 1;
    uint8 public constant DROP_UNREGISTERED = 2;
    uint8 public constant DROP_UNWATCHED = 3;

    struct Market {
        address pool;
        uint256 tickSize;
        uint256 subscriptionId;
    }

    struct Trader {
        bool active;
        uint16 slippageBps;
        uint256 deposit;
    }

    /// A retry waiting for its Schedule callback.
    struct Pending {
        uint128 ceiling; // most the position may be when the retry runs
        bool isLong;
        uint8 attempts; // attempts already made
        uint64 dueMs; // 0 when nothing is pending
        uint64 lastUpdate; // the position's lastUpdatedTimestampNs right after our close
    }

    struct Job {
        address account;
        address pool;
    }

    address public immutable admin;
    IMarginBank public immutable marginBank;
    /// Taken from the trader's deposit for every close attempt, to pay for the callback gas.
    /// Fixed at deploy, so the admin cannot raise it later.
    uint256 public immutable feePerAttempt;
    uint256 public immutable retryDelayMs;
    uint64 public immutable retryGasLimit;
    /// Gas one close attempt needs. A callback with less reverts as a whole, so a starved
    /// callback (a low gas limit, or someone else's Schedule subscription aimed at this
    /// handler) cannot burn an attempt or a fee: the jobs stay booked.
    uint256 public immutable minAttemptGas;

    mapping(address registry => Market) public markets;
    mapping(address pool => uint256) public tickOf;
    mapping(address pool => bool) public watchedPool;
    uint256 public activeMarkets;
    mapping(address account => Trader) public traders;
    mapping(address account => mapping(address pool => Pending)) public pending;
    mapping(uint256 dueMs => Job[]) internal jobs;
    mapping(uint256 dueMs => uint256) public scheduleSubscription;
    /// Sum of all trader deposits: the part of the balance that is not the admin's.
    uint256 public totalDeposits;
    /// Stop events already handled, by (registry, cancelled order, triggered order). Anyone can
    /// point an extra subscription of their own at this handler; a repeat must not reset
    /// the attempts or charge the trader again.
    mapping(bytes32 => bool) public handledStop;
    uint256 public closes;

    event Watching(address indexed registry, address indexed pool, uint256 subscriptionId);
    event Unwatched(address indexed registry, uint256 subscriptionId);
    event Registered(address indexed account, uint16 slippageBps, uint256 deposit);
    event Unregistered(address indexed account, uint256 refund);
    event GapClosed(
        address indexed account,
        address indexed pool,
        uint8 attempt,
        bool isBid,
        uint256 quantity,
        uint256 price,
        bool success,
        uint128 orderId
    );
    event CloseFailed(address indexed account, address indexed pool, uint8 attempt, bytes reason);
    event NothingOpen(address indexed account, address indexed pool);
    event RetryScheduled(address indexed account, address indexed pool, uint8 attempt, uint256 dueMs, uint256 ceiling);
    event ScheduleFailed(address indexed account, address indexed pool, bytes reason);
    event GapDropped(address indexed account, address indexed pool, uint8 why);
    event GaveUp(address indexed account, address indexed pool, uint256 stillOpen);
    event Unfunded(address indexed account, address indexed pool);
    event GasLow(address indexed registry, uint256 balance, uint256 floor);

    error NotAdmin();
    error NotSelf();
    error AlreadyWatching();
    error NotWatching();
    error BadSlippage();
    error BadConfig();
    error NotRegistered();
    error TooMuch();
    error TransferFailed();
    error LowGas();
    error LowBalance();

    modifier onlyAdmin() {
        if (msg.sender != admin) revert NotAdmin();
        _;
    }

    constructor(
        address marginBank_,
        uint256 feePerAttempt_,
        uint256 retryDelayMs_,
        uint64 retryGasLimit_,
        uint256 minAttemptGas_
    ) payable {
        // The precompile wants a schedule at least a second and a millisecond ahead.
        if (retryDelayMs_ < 2_000 || retryDelayMs_ > 600_000) revert BadConfig();
        if (retryGasLimit_ > SomniaExtensions.MAXIMUM_HANDLER_GAS_LIMIT) revert BadConfig();
        // A full slot of retries has to fit in one callback.
        if (minAttemptGas_ == 0) revert BadConfig();
        if (retryGasLimit_ < _slotGas(minAttemptGas_) * MAX_JOBS_PER_SLOT + SLOT_OVERHEAD_GAS) revert BadConfig();
        minAttemptGas = minAttemptGas_;
        admin = msg.sender;
        marginBank = IMarginBank(marginBank_);
        feePerAttempt = feePerAttempt_;
        retryDelayMs = retryDelayMs_;
        retryGasLimit = retryGasLimit_;
    }

    /// Admin funds: the 32 SOMI/STT the precompile asks of a subscription owner, and gas.
    receive() external payable {}

    // ---------------------------------------------------------------- traders

    /// @notice Join, or change your slippage, and add to your gas deposit. Only for yourself.
    /// You also have to grant this contract placeOrderFor on each pool you want guarded
    /// (operator registry: setOperatorApprovalForPool(pool, this, [placeOrderFor], true)).
    function register(uint16 slippageBps) external payable {
        if (slippageBps == 0 || slippageBps > MAX_SLIPPAGE_BPS) revert BadSlippage();
        Trader storage t = traders[msg.sender];
        t.active = true;
        t.slippageBps = slippageBps;
        t.deposit += msg.value;
        totalDeposits += msg.value;
        emit Registered(msg.sender, slippageBps, t.deposit);
    }

    /// @notice Add to your gas deposit.
    function topUp() external payable {
        Trader storage t = traders[msg.sender];
        if (!t.active) revert NotRegistered();
        t.deposit += msg.value;
        totalDeposits += msg.value;
        emit Registered(msg.sender, t.slippageBps, t.deposit);
    }

    /// @notice Leave and take the rest of your deposit back. Pending retries are dropped
    /// when they come due.
    function unregister() external {
        Trader storage t = traders[msg.sender];
        if (!t.active) revert NotRegistered();
        uint256 refund = t.deposit;
        t.active = false;
        t.deposit = 0;
        totalDeposits -= refund;
        emit Unregistered(msg.sender, refund);
        (bool ok,) = msg.sender.call{value: refund}("");
        if (!ok) revert TransferFailed();
    }

    // ---------------------------------------------------------------- admin

    /// @notice Subscribe to a market's stop registry for all owners. The contract must
    /// hold 32 SOMI/STT (Somnia's sybil check).
    function watch(address registry, address pool, uint256 tickSize, uint64 gasLimit, uint64 priorityFeePerGas)
        external
        onlyAdmin
        returns (uint256 subscriptionId)
    {
        if (markets[registry].pool != address(0)) revert AlreadyWatching();
        if (address(this).balance < gasFloor()) revert LowBalance();
        if (pool == address(0) || tickSize == 0 || gasLimit < minAttemptGas + AFTER_SEND_GAS + SLOT_OVERHEAD_GAS) {
            revert BadConfig();
        }
        SomniaExtensions.SubscriptionFilter memory filter = SomniaExtensions.SubscriptionFilter({
            eventTopics: [LINKED_ORDER_CANCELLED, bytes32(0), bytes32(0), bytes32(0)],
            origin: address(0),
            emitter: registry
        });
        SomniaExtensions.SubscriptionOptions memory options = SomniaExtensions.SubscriptionOptions({
            priorityFeePerGas: priorityFeePerGas,
            maxFeePerGas: 0,
            gasLimit: gasLimit
        });
        subscriptionId = SomniaExtensions.subscribe(address(this), filter, options);
        markets[registry] = Market({pool: pool, tickSize: tickSize, subscriptionId: subscriptionId});
        tickOf[pool] = tickSize;
        watchedPool[pool] = true;
        activeMarkets += 1;
        emit Watching(registry, pool, subscriptionId);
    }

    function unwatch(address registry) external onlyAdmin {
        Market memory m = markets[registry];
        if (m.pool == address(0)) revert NotWatching();
        _forget(registry, m);
        SomniaExtensions.unsubscribe(m.subscriptionId);
    }

    function _forget(address registry, Market memory m) internal {
        delete markets[registry];
        watchedPool[m.pool] = false; // booked retries on this pool are dropped when they come due
        activeMarkets -= 1;
        emit Unwatched(registry, m.subscriptionId);
    }

    /// @notice The least the balance must hold while a market is watched: every trader
    /// deposit, the 32 SOMI/STT a subscription owner must keep, and GAS_BUFFER.
    function gasFloor() public view returns (uint256) {
        return totalDeposits + SomniaExtensions.SUBSCRIPTION_OWNER_MINIMUM_BALANCE + GAS_BUFFER;
    }

    /// @notice The admin can take only what is not a trader deposit. While any market is
    /// watched, gasFloor() stays: the 32 SOMI/STT a subscription owner must hold and the
    /// gas buffer, or the markets would stop on the next stop event.
    function withdraw(uint256 amount) external onlyAdmin {
        uint256 reserved = activeMarkets > 0 ? gasFloor() : totalDeposits;
        uint256 bal = address(this).balance;
        if (bal < reserved || amount > bal - reserved) revert TooMuch();
        (bool ok,) = admin.call{value: amount}("");
        if (!ok) revert TransferFailed();
    }

    /// @notice Books a Schedule callback. External only so a failure can be caught; only
    /// this contract may call it.
    function scheduleAt(uint256 dueMs) external returns (uint256) {
        if (msg.sender != address(this)) revert NotSelf();
        SomniaExtensions.SubscriptionOptions memory options =
            SomniaExtensions.SubscriptionOptions({priorityFeePerGas: 0, maxFeePerGas: 0, gasLimit: retryGasLimit});
        return SomniaExtensions.scheduleSubscriptionAtTimestamp(address(this), dueMs, options);
    }

    // ---------------------------------------------------------------- callbacks

    function _onEvent(address emitter, bytes32[] calldata eventTopics, bytes calldata) internal override {
        if (eventTopics.length == 0) return;
        bytes32 sig = eventTopics[0];

        if (sig == SCHEDULE) {
            if (emitter != PRECOMPILE || eventTopics.length < 2) return;
            _runJobs(uint256(eventTopics[1]));
            return;
        }

        // The subscription filters already, but a handler should not trust it alone.
        if (sig != LINKED_ORDER_CANCELLED || eventTopics.length < 4) return;
        Market memory m = markets[emitter];
        if (m.pool == address(0)) return;
        // The admin's part of the balance is spent: stop watching this market before its
        // stops, ours or anyone's, start costing trader deposits. Checked before the owner,
        // because stops of strangers cost gas too.
        uint256 floor = gasFloor();
        if (address(this).balance < floor) {
            // Forget the market only once its subscription is really gone. If the chain
            // refuses, the market stays recorded (so unwatch() still works and the reserve
            // stays counted), nothing is sent, and the next stop tries again.
            (bool ok,) = PRECOMPILE.call(abi.encodeWithSignature("unsubscribe(uint256)", m.subscriptionId));
            if (ok) _forget(emitter, m);
            emit GasLow(emitter, address(this).balance, floor);
            return;
        }
        address owner = address(uint160(uint256(eventTopics[3])));
        if (!traders[owner].active) return;
        // Starved delivery (a low gas limit, or someone else's subscription aimed here):
        // revert before anything is sent or marked, so the stop is not used up.
        if (gasleft() < minAttemptGas + AFTER_SEND_GAS) revert LowGas();
        bytes32 key = keccak256(abi.encode(emitter, eventTopics[1], eventTopics[2]));
        if (handledStop[key]) return;
        handledStop[key] = true;

        // A stop just fired: this starts over, an older retry on the pool is stale.
        delete pending[owner][m.pool];
        Pending memory fresh;
        _attempt(owner, m.pool, fresh);
    }

    function _runJobs(uint256 dueMs) internal {
        Job[] memory list = jobs[dueMs];
        // Not enough gas for the whole slot: revert before any order goes out, so every job
        // stays booked and a properly funded delivery of the same Schedule can run them.
        uint256 perJob = minAttemptGas + AFTER_SEND_GAS;
        if (gasleft() < list.length * _slotGas(minAttemptGas) + SLOT_OVERHEAD_GAS / 2) revert LowGas();
        delete jobs[dueMs];
        uint256 sub = scheduleSubscription[dueMs];
        if (sub != 0) {
            delete scheduleSubscription[dueMs];
            // A schedule fires once; if the chain already removed it this just fails, which is fine.
            (bool ok,) = PRECOMPILE.call(abi.encodeWithSignature("unsubscribe(uint256)", sub));
            ok;
        }
        for (uint256 i = 0; i < list.length; i++) {
            // Each job in its own call with its own gas: one that fails cannot undo or
            // starve the others, which belong to other traders.
            try this.runJob{gas: perJob}(list[i].account, list[i].pool, dueMs) {}
            catch (bytes memory reason) {
                emit CloseFailed(list[i].account, list[i].pool, 0, reason);
                _rebook(list[i].account, list[i].pool, dueMs);
            }
        }
    }

    /// A job whose call failed as a whole (its state rolled back, so its retry is still
    /// recorded for this slot) is booked again for a later one. That counts as an attempt,
    /// so a job that always fails stops after MAX_ATTEMPTS like any other.
    function _rebook(address account, address pool, uint256 dueMs) internal {
        Pending memory p = pending[account][pool];
        if (p.dueMs != dueMs) return;
        delete pending[account][pool];
        if (p.attempts + 1 >= MAX_ATTEMPTS) {
            emit GaveUp(account, pool, p.ceiling);
            return;
        }
        _schedule(account, pool, p.attempts + 1, p.ceiling, p.isLong, p.lastUpdate);
    }

    /// Gas one job takes in a retry slot: the attempt, the follow-up kept back from the
    /// order, and a rebook if the job's own call fails.
    function _slotGas(uint256 minAttemptGas_) internal pure returns (uint256) {
        return minAttemptGas_ + 2 * AFTER_SEND_GAS;
    }

    /// @notice One booked retry. External only so _runJobs can isolate it; only this
    /// contract may call it.
    function runJob(address account, address pool, uint256 dueMs) external {
        if (msg.sender != address(this)) revert NotSelf();
        Pending memory p = pending[account][pool];
        if (p.dueMs != dueMs) return; // replaced by a newer stop or already handled
        delete pending[account][pool];
        if (!traders[account].active) {
            emit GapDropped(account, pool, DROP_UNREGISTERED);
            return;
        }
        _attempt(account, pool, p);
    }

    /// One close attempt. `p.ceiling` is 0 on the first attempt (the stop just fired, close
    /// whatever is open). On a retry the position must be exactly as our last close left it:
    /// same side, no bigger, and not touched since (lastUpdatedTimestampNs unchanged). Any
    /// change means the trader traded in between, and the retry leaves it alone.
    function _attempt(address owner, address pool, Pending memory p) internal {
        uint8 attempt = p.attempts + 1;
        if (!watchedPool[pool]) {
            emit GapDropped(owner, pool, DROP_UNWATCHED);
            return;
        }
        (bool ok, int128 size, uint64 updated) = _read(owner, pool);
        if (!ok) {
            emit CloseFailed(owner, pool, attempt, "position read");
            return;
        }
        if (size == 0) {
            emit NothingOpen(owner, pool);
            return;
        }
        bool isLong = size > 0;
        uint256 qty = _abs(size);
        if (p.ceiling != 0 && (isLong != p.isLong || qty > p.ceiling || updated != p.lastUpdate)) {
            emit GapDropped(owner, pool, DROP_NEW_TRADE);
            return;
        }

        Trader storage t = traders[owner];
        if (t.deposit < feePerAttempt) {
            emit Unfunded(owner, pool);
            return;
        }
        t.deposit -= feePerAttempt;
        totalDeposits -= feePerAttempt;

        // Closing a long sells, closing a short buys. The quantity is the live size, so the
        // order can only reduce and never flip.
        _send(owner, pool, attempt, !isLong, qty, t.slippageBps);

        (bool ok2, int128 left, uint64 updatedAfter) = _read(owner, pool);
        if (!ok2 || left == 0) return;
        uint256 leftQty = _abs(left);
        // A reduce order cannot do this; if it happens anyway, do not chase it.
        if ((left > 0) != isLong || leftQty > qty) {
            emit GapDropped(owner, pool, DROP_NEW_TRADE);
            return;
        }
        if (attempt >= MAX_ATTEMPTS) {
            emit GaveUp(owner, pool, leftQty);
            return;
        }
        _schedule(owner, pool, attempt, leftQty, isLong, updatedAfter);
    }

    /// The live position, or ok=false if the bank call fails or returns a size we cannot negate.
    function _read(address owner, address pool) internal view returns (bool ok, int128 size, uint64 updated) {
        try marginBank.getPosition(owner, pool) returns (int128 s, uint128, int256, uint64 u) {
            if (s == type(int128).min) return (false, 0, 0);
            return (true, s, u);
        } catch {
            return (false, 0, 0);
        }
    }

    /// Sends one reduce IOC. Never reverts: a failure is an event, and the caller retries.
    function _send(address owner, address pool, uint8 attempt, bool isBid, uint256 qty, uint256 slippageBps) internal {
        // The pool calls get a cap, so AFTER_SEND_GAS is always left for the follow-up and
        // nothing ever has to revert after an order went out.
        uint256 price;
        try IPerpPool(pool).getMarkPrice{gas: _cap()}() returns (uint256 mark) {
            price = limitPrice(mark, tickOf[pool], isBid, slippageBps);
        } catch (bytes memory reason) {
            emit CloseFailed(owner, pool, attempt, reason);
            return;
        }
        // A sell limit rounded down to 0 would accept any price: never send that.
        if (price == 0) {
            emit CloseFailed(owner, pool, attempt, "zero price");
            return;
        }
        _place(owner, pool, attempt, isBid, qty, price);
    }

    function _place(address owner, address pool, uint8 attempt, bool isBid, uint256 qty, uint256 price) internal {
        uint64 expire = uint64((block.timestamp + 300) * 1e9);
        try IPerpPool(pool).placeOrderFor{gas: _cap()}(
            owner, isBid, 0, price, qty, expire, ORDER_TYPE_IOC, 0, address(0), 0
        ) returns (bool success, uint128 orderId) {
            if (success) closes += 1;
            emit GapClosed(owner, pool, attempt, isBid, qty, price, success, orderId);
        } catch (bytes memory reason) {
            emit CloseFailed(owner, pool, attempt, reason);
        }
    }

    function _schedule(address owner, address pool, uint8 attempts, uint256 ceiling, bool isLong, uint64 lastUpdate)
        internal
    {
        uint256 due = block.timestamp * 1000 + retryDelayMs;
        while (jobs[due].length >= MAX_JOBS_PER_SLOT) due += 1;
        if (scheduleSubscription[due] == 0) {
            try this.scheduleAt(due) returns (uint256 id) {
                scheduleSubscription[due] = id;
            } catch (bytes memory reason) {
                emit ScheduleFailed(owner, pool, reason);
                return;
            }
        }
        jobs[due].push(Job({account: owner, pool: pool}));
        pending[owner][pool] =
            Pending({ceiling: uint128(ceiling), isLong: isLong, attempts: attempts, dueMs: uint64(due), lastUpdate: lastUpdate});
        emit RetryScheduled(owner, pool, attempts + 1, due, ceiling);
    }

    /// @notice Worst price the IOC accepts: below the mark when selling, above when buying,
    /// aligned to the tick so the pool accepts it.
    function limitPrice(uint256 mark, uint256 tick, bool isBid, uint256 slippageBps) public pure returns (uint256) {
        if (isBid) {
            uint256 up = (mark * (BPS + slippageBps)) / BPS;
            return ((up + tick - 1) / tick) * tick;
        }
        uint256 down = (mark * (BPS - slippageBps)) / BPS;
        return (down / tick) * tick;
    }

    function jobsAt(uint256 dueMs) external view returns (Job[] memory) {
        return jobs[dueMs];
    }

    function _cap() internal view returns (uint256) {
        uint256 g = gasleft();
        return g > AFTER_SEND_GAS ? g - AFTER_SEND_GAS : 0;
    }

    function _abs(int128 v) internal pure returns (uint256) {
        return uint256(uint128(v < 0 ? -v : v));
    }
}
