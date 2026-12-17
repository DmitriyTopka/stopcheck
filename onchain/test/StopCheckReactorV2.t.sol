// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {StopCheckReactorV2} from "../src/StopCheckReactorV2.sol";
import {SomniaEventHandler} from "@somnia-chain/reactivity-contracts/contracts/SomniaEventHandler.sol";
import {ISomniaReactivityPrecompile} from
    "@somnia-chain/reactivity-contracts/contracts/interfaces/ISomniaReactivityPrecompile.sol";

contract Bank2 {
    mapping(address => mapping(address => int128)) public sizes;
    mapping(address => mapping(address => uint64)) public updatedAt;
    uint64 nonce;
    bool public broken;

    /// Every change stamps a new lastUpdatedTimestampNs, like the real bank.
    function set(address account, address pool, int128 size) external {
        sizes[account][pool] = size;
        nonce += 1;
        updatedAt[account][pool] = uint64(block.timestamp) * 1e9 + nonce;
    }

    function setBroken(bool b) external {
        broken = b;
    }

    function getPosition(address account, address pool) external view returns (int128, uint128, int256, uint64) {
        require(!broken, "bank down");
        return (sizes[account][pool], 0, 0, updatedAt[account][pool]);
    }
}

/// A pool that fills a share of each order by moving the position in the bank, or rejects it.
contract FillPool {
    Bank2 public bank;
    uint256 public mark = 10.03e18;
    uint256 public fillBps = 10_000;
    bool public reject;
    bool public markBroken;
    uint256 public burn;
    uint256 public calls;
    address public lastOwner;
    bool public lastIsBid;
    uint256 public lastQty;
    uint256 public lastPrice;

    constructor(Bank2 b) {
        bank = b;
    }

    function setFill(uint256 bps) external {
        fillBps = bps;
    }

    function setReject(bool r) external {
        reject = r;
    }

    function _burn(uint256 n) internal pure {
        for (uint256 i = 0; i < n; i++) {
            assembly { pop(keccak256(0, 32)) }
        }
    }

    function setBurn(uint256 iterations) external {
        burn = iterations;
    }

    mapping(address => uint256) public burnFor;

    function setBurnFor(address owner, uint256 iterations) external {
        burnFor[owner] = iterations;
    }

    function setMarkBroken(bool r) external {
        markBroken = r;
    }

    function getMarkPrice() external view returns (uint256) {
        require(!markBroken, "no mark");
        return mark;
    }

    function placeOrderFor(address owner, bool isBid, uint64, uint256 price, uint256 quantity, uint64, uint8, uint8, address, uint96)
        external
        payable
        returns (bool, uint128)
    {
        require(!reject, "operator not authorized");
        _burn(burn + burnFor[owner]);
        calls += 1;
        lastOwner = owner;
        lastIsBid = isBid;
        lastQty = quantity;
        lastPrice = price;
        (int128 size,,,) = bank.getPosition(owner, address(this));
        int128 filled = int128(int256((quantity * fillBps) / 10_000));
        bank.set(owner, address(this), size > 0 ? size - filled : size + filled);
        return (true, uint128(calls));
    }
}

/// Stands in for the Reactivity precompile at 0x0100.
contract Precompile2 {
    uint256 public next;
    uint256 public subscribeCount;
    bytes32 public lastTopic0;
    bytes32 public lastTopic1;
    bytes32 public lastTopic3;
    address public lastEmitter;
    uint64 public lastGasLimit;
    uint256 public unsubscribed;
    bool public failSubscribe;

    function setFailSubscribe(bool f) external {
        failSubscribe = f;
    }

    function subscribe(ISomniaReactivityPrecompile.SubscriptionData calldata d) external returns (uint256) {
        require(!failSubscribe, "subscribe off");
        subscribeCount += 1;
        lastTopic0 = d.eventTopics[0];
        lastTopic1 = d.eventTopics[1];
        lastTopic3 = d.eventTopics[3];
        lastEmitter = d.emitter;
        lastGasLimit = d.gasLimit;
        next += 1;
        return 100 + next;
    }

    bool public failUnsubscribe;

    function setFailUnsubscribe(bool f) external {
        failUnsubscribe = f;
    }

    function unsubscribe(uint256 id) external {
        require(!failUnsubscribe, "unsubscribe off");
        unsubscribed = id;
    }
}

contract StopCheckReactorV2Test is Test {
    address constant PRECOMPILE = address(0x0100);
    address constant ALICE = address(0xA11CE);
    address constant BOB = address(0xB0B);
    address constant REGISTRY = address(0x1C3F);
    uint256 constant TICK = 1e15;
    uint256 constant FEE = 0.1 ether;
    uint256 constant DELAY = 15_000;
    uint256 constant MIN_GAS = 600_000;

    StopCheckReactorV2 reactor;
    Bank2 bank;
    FillPool pool;
    Precompile2 pc;

    /// The test contract is the admin, so it takes the withdrawals.
    receive() external payable {}

    function setUp() public {
        vm.etch(PRECOMPILE, address(new Precompile2()).code);
        pc = Precompile2(PRECOMPILE);
        bank = new Bank2();
        pool = new FillPool(bank);
        reactor = new StopCheckReactorV2(address(bank), FEE, DELAY, 9_000_000, MIN_GAS);
        vm.deal(address(reactor), 33 ether);
        reactor.watch(REGISTRY, address(pool), TICK, 5_000_000, 0); // >= MIN_GAS + 0.7M + 0.3M
        vm.deal(ALICE, 10 ether);
        vm.deal(BOB, 10 ether);
        vm.prank(ALICE);
        reactor.register{value: 1 ether}(200);
        vm.warp(1_800_000_000);
    }

    function stopTopics(address owner) internal pure returns (bytes32[] memory t) {
        t = new bytes32[](4);
        t[0] = keccak256("LinkedOrderCancelled(uint128,uint128,address,uint256)");
        t[1] = bytes32(uint256(11));
        t[2] = bytes32(uint256(12));
        t[3] = bytes32(uint256(uint160(owner)));
    }

    uint256 stopId = 11;

    /// Every call is a new stop (fresh order ids), like the chain.
    function fireStop(address owner) internal {
        bytes32[] memory t = stopTopics(owner);
        stopId += 2;
        t[1] = bytes32(stopId);
        t[2] = bytes32(stopId + 1);
        vm.prank(PRECOMPILE);
        reactor.onEvent(REGISTRY, t, abi.encode(uint256(0.15 ether)));
    }

    function fireSchedule(uint256 dueMs) internal {
        bytes32[] memory t = new bytes32[](2);
        t[0] = keccak256("Schedule(uint256)");
        t[1] = bytes32(dueMs);
        vm.prank(PRECOMPILE);
        reactor.onEvent(PRECOMPILE, t, "");
    }

    function due() internal view returns (uint256) {
        return block.timestamp * 1000 + DELAY;
    }

    // ------------------------------------------------ shared, opt in

    function test_oneSubscriptionPerMarketForEveryOwner() public view {
        assertEq(pc.lastEmitter(), REGISTRY);
        assertEq(pc.lastTopic0(), keccak256("LinkedOrderCancelled(uint128,uint128,address,uint256)"));
        assertEq(pc.lastTopic3(), bytes32(0), "no owner filter: one subscription serves all traders");
        (address p,,) = reactor.markets(REGISTRY);
        assertEq(p, address(pool));
    }

    function test_aTraderJoinsWithoutDeploying() public {
        bank.set(BOB, address(pool), 2e18);
        fireStop(BOB);
        assertEq(pool.calls(), 0, "not registered yet");
        vm.prank(BOB);
        reactor.register{value: 0.5 ether}(300);
        fireStop(BOB);
        assertEq(pool.calls(), 1);
        assertEq(pool.lastOwner(), BOB);
        assertEq(pool.lastQty(), 2e18);
        // Bob's own 3%: 10.03 * 0.97 = 9.7291, down to the tick
        assertEq(pool.lastPrice(), 9.729e18);
    }

    function test_registerIsOnlyForYourself() public {
        // There is no way to name another account: register() always uses msg.sender.
        vm.prank(BOB);
        reactor.register{value: 0.5 ether}(200);
        (bool aliceActive,, uint256 aliceDeposit) = reactor.traders(ALICE);
        (bool bobActive,, uint256 bobDeposit) = reactor.traders(BOB);
        assertTrue(aliceActive && bobActive);
        assertEq(aliceDeposit, 1 ether);
        assertEq(bobDeposit, 0.5 ether);
    }

    function test_slippageIsCapped() public {
        vm.startPrank(BOB);
        vm.expectRevert(StopCheckReactorV2.BadSlippage.selector);
        reactor.register(0);
        vm.expectRevert(StopCheckReactorV2.BadSlippage.selector);
        reactor.register(1_001);
        vm.stopPrank();
    }

    function test_unregisterRefundsAndStopsGuarding() public {
        uint256 before = ALICE.balance;
        vm.prank(ALICE);
        reactor.unregister();
        assertEq(ALICE.balance, before + 1 ether);
        assertEq(reactor.totalDeposits(), 0);
        bank.set(ALICE, address(pool), 2e18);
        fireStop(ALICE);
        assertEq(pool.calls(), 0);
    }

    function test_theAdminCannotTakeDepositsOrTheSubscriptionReserve() public {
        // balance 33 (admin) + 1 (Alice); while a market is watched gasFloor() stays:
        // 1 deposit + 32 reserve + 1 gas buffer = all 34
        assertEq(reactor.gasFloor(), 34 ether);
        vm.expectRevert(StopCheckReactorV2.TooMuch.selector);
        reactor.withdraw(1);
        vm.deal(address(reactor), 35 ether);
        vm.expectRevert(StopCheckReactorV2.TooMuch.selector);
        reactor.withdraw(1 ether + 1);
        reactor.withdraw(1 ether);
        assertEq(address(reactor).balance, 34 ether);
        // after unwatch only the deposit stays
        reactor.unwatch(REGISTRY);
        vm.expectRevert(StopCheckReactorV2.TooMuch.selector);
        reactor.withdraw(33 ether + 1);
        reactor.withdraw(33 ether);
        uint256 before = ALICE.balance;
        vm.prank(ALICE);
        reactor.unregister();
        assertEq(ALICE.balance, before + 1 ether);
    }

    function test_whenGasRunsLowTheMarketStopsBeforeDeposits() public {
        bank.set(ALICE, address(pool), 2e18);
        // callbacks for strangers' stops ate the admin's part: 33.5 < floor 34
        vm.deal(address(reactor), 33.5 ether);
        vm.expectEmit(true, false, false, true, address(reactor));
        emit StopCheckReactorV2.GasLow(REGISTRY, 33.5 ether, 34 ether);
        fireStop(ALICE);
        assertEq(pool.calls(), 0, "nothing is sent on an unfunded callback");
        (address p,,) = reactor.markets(REGISTRY);
        assertEq(p, address(0), "the market is no longer watched");
        assertEq(reactor.activeMarkets(), 0);
        assertEq(pc.unsubscribed(), 101, "its subscription is dropped");
        // later stops are ignored, the deposit is whole and comes back
        fireStop(ALICE);
        assertEq(pool.calls(), 0);
        uint256 before = ALICE.balance;
        vm.prank(ALICE);
        reactor.unregister();
        assertEq(ALICE.balance, before + 1 ether);
    }

    function test_aStrangersStopAlsoTripsTheFloor() public {
        vm.deal(address(reactor), 33.9 ether);
        fireStop(BOB); // BOB never registered, but his stop costs gas too
        assertEq(reactor.activeMarkets(), 0);
    }

    function test_ifTheUnsubscribeFailsTheMarketStaysRecorded() public {
        bank.set(ALICE, address(pool), 2e18);
        vm.deal(address(reactor), 33.5 ether);
        pc.setFailUnsubscribe(true);
        fireStop(ALICE);
        assertEq(pool.calls(), 0, "still nothing is sent");
        (address p,,) = reactor.markets(REGISTRY);
        assertEq(p, address(pool), "the market is kept while its subscription lives");
        assertEq(reactor.activeMarkets(), 1);
        // the next stop tries again and, once the chain allows it, drops the market
        pc.setFailUnsubscribe(false);
        fireStop(ALICE);
        assertEq(reactor.activeMarkets(), 0);
        assertEq(pc.unsubscribed(), 101);
        assertEq(pool.calls(), 0);
    }

    function test_watchNeedsTheFloor() public {
        reactor.unwatch(REGISTRY);
        vm.deal(address(reactor), 33.9 ether); // floor is 34 with Alice's deposit
        vm.expectRevert(StopCheckReactorV2.LowBalance.selector);
        reactor.watch(REGISTRY, address(pool), TICK, 5_000_000, 0);
        vm.deal(address(reactor), 34 ether);
        reactor.watch(REGISTRY, address(pool), TICK, 5_000_000, 0);
        assertEq(reactor.activeMarkets(), 1);
    }

    function test_whenGasEatsIntoDepositsTheAdminGetsNothing() public {
        // Callback gas is charged to the balance; simulate it draining below the deposits.
        vm.deal(address(reactor), 0.5 ether);
        vm.expectRevert(StopCheckReactorV2.TooMuch.selector);
        reactor.withdraw(1);
    }

    function test_eachAttemptIsPaidFromTheTradersDeposit() public {
        bank.set(ALICE, address(pool), 2e18);
        fireStop(ALICE);
        (,, uint256 d) = reactor.traders(ALICE);
        assertEq(d, 1 ether - FEE);
        assertEq(reactor.totalDeposits(), 1 ether - FEE);
    }

    function test_anEmptyDepositIsNotServed() public {
        vm.prank(BOB);
        reactor.register{value: FEE - 1}(200);
        bank.set(BOB, address(pool), 2e18);
        fireStop(BOB);
        assertEq(pool.calls(), 0);
    }

    function test_onlyAdminManagesMarketsAndFunds() public {
        vm.startPrank(BOB);
        vm.expectRevert(StopCheckReactorV2.NotAdmin.selector);
        reactor.watch(address(0x2), address(pool), TICK, 5_000_000, 0);
        vm.expectRevert(StopCheckReactorV2.NotAdmin.selector);
        reactor.unwatch(REGISTRY);
        vm.expectRevert(StopCheckReactorV2.NotAdmin.selector);
        reactor.withdraw(1);
        vm.expectRevert(StopCheckReactorV2.NotSelf.selector);
        reactor.scheduleAt(due());
        vm.stopPrank();
    }

    function test_onlyThePrecompileCanCallTheHandler() public {
        vm.expectRevert(SomniaEventHandler.OnlyReactivityPrecompile.selector);
        reactor.onEvent(REGISTRY, stopTopics(ALICE), "");
    }

    function test_aScheduleFromAnotherEmitterIsIgnored() public {
        bank.set(ALICE, address(pool), 2e18);
        pool.setFill(5_000);
        fireStop(ALICE);
        bytes32[] memory t = new bytes32[](2);
        t[0] = keccak256("Schedule(uint256)");
        t[1] = bytes32(due());
        vm.prank(PRECOMPILE);
        reactor.onEvent(address(0xDEAD), t, "");
        assertEq(pool.calls(), 1, "only the precompile's own Schedule runs retries");
    }

    // ------------------------------------------------ the close and the retry

    function test_aFullFillNeedsNoRetry() public {
        bank.set(ALICE, address(pool), 2e18);
        fireStop(ALICE);
        assertEq(pool.calls(), 1);
        assertFalse(pool.lastIsBid(), "closing a long sells");
        (,,, uint64 dueMs,) = reactor.pending(ALICE, address(pool));
        assertEq(dueMs, 0);
        assertEq(pc.subscribeCount(), 1, "only the market subscription");
        assertEq(reactor.closes(), 1);
    }

    function test_aPartialFillIsRetriedOnTheTimer() public {
        bank.set(ALICE, address(pool), 2e18);
        pool.setFill(5_000);
        uint256 d = due();
        fireStop(ALICE);
        (,, int256 left1) = _size(ALICE);
        assertEq(left1, 1e18, "half filled");
        assertEq(pc.subscribeCount(), 2, "a Schedule subscription was booked");
        assertEq(pc.lastTopic1(), bytes32(d));
        assertEq(pc.lastEmitter(), PRECOMPILE);
        assertEq(pc.lastGasLimit(), 9_000_000);

        pool.setFill(10_000);
        vm.warp(block.timestamp + 15);
        fireSchedule(d);
        assertEq(pool.calls(), 2);
        assertEq(pool.lastQty(), 1e18, "the retry closes only what was left");
        (,, int256 left2) = _size(ALICE);
        assertEq(left2, 0);
        assertEq(pc.unsubscribed(), 102, "the used schedule is cleaned up");
    }

    function test_aRejectedCloseIsRetried() public {
        bank.set(ALICE, address(pool), -3e18);
        pool.setReject(true);
        uint256 d = due();
        fireStop(ALICE);
        assertEq(pool.calls(), 0);
        (uint128 ceiling, bool isLong, uint8 attempts, uint64 dueMs,) = reactor.pending(ALICE, address(pool));
        assertEq(ceiling, 3e18);
        assertFalse(isLong);
        assertEq(attempts, 1);
        assertEq(dueMs, d);

        pool.setReject(false);
        vm.warp(block.timestamp + 15);
        fireSchedule(d);
        assertEq(pool.calls(), 1);
        assertTrue(pool.lastIsBid(), "closing a short buys");
        assertEq(pool.lastQty(), 3e18);
    }

    function test_aBrokenMarkReadIsRetriedToo() public {
        bank.set(ALICE, address(pool), 2e18);
        pool.setMarkBroken(true);
        uint256 d = due();
        fireStop(ALICE);
        assertEq(pool.calls(), 0);
        pool.setMarkBroken(false);
        vm.warp(block.timestamp + 15);
        fireSchedule(d);
        assertEq(pool.calls(), 1);
    }

    function test_givesUpAfterThreeAttempts() public {
        bank.set(ALICE, address(pool), 2e18);
        pool.setReject(true);
        uint256 d1 = due();
        fireStop(ALICE);
        vm.warp(block.timestamp + 15);
        uint256 d2 = due();
        fireSchedule(d1);
        vm.warp(block.timestamp + 15);
        fireSchedule(d2);
        (,,, uint64 dueMs,) = reactor.pending(ALICE, address(pool));
        assertEq(dueMs, 0, "nothing more is booked after the third attempt");
        (,, uint256 dep) = reactor.traders(ALICE);
        assertEq(dep, 1 ether - 3 * FEE);
    }

    function test_aRetryNeverClosesANewBiggerTrade() public {
        bank.set(ALICE, address(pool), 2e18);
        pool.setFill(5_000);
        uint256 d = due();
        fireStop(ALICE);
        // The trader opens more before the retry: 1 left + 4 new.
        bank.set(ALICE, address(pool), 5e18);
        fireSchedule(d);
        assertEq(pool.calls(), 1, "no second close");
        (,, int256 s) = _size(ALICE);
        assertEq(s, 5e18);
    }

    function test_aRetryNeverClosesAFlippedPosition() public {
        bank.set(ALICE, address(pool), 2e18);
        pool.setFill(5_000);
        uint256 d = due();
        fireStop(ALICE);
        bank.set(ALICE, address(pool), -1e18);
        fireSchedule(d);
        assertEq(pool.calls(), 1);
    }

    function test_aRetryLeavesAPositionTheTraderTouched() public {
        bank.set(ALICE, address(pool), 2e18);
        pool.setFill(5_000);
        uint256 d = due();
        fireStop(ALICE);
        bank.set(ALICE, address(pool), 0.4e18); // the trader closed some by hand
        pool.setFill(10_000);
        vm.warp(block.timestamp + 15);
        fireSchedule(d);
        assertEq(pool.calls(), 1, "a touched position is the trader's call");
    }

    function test_aRetryNeverClosesANewSmallerTrade() public {
        bank.set(ALICE, address(pool), 2e18);
        pool.setFill(5_000);
        uint256 d = due();
        fireStop(ALICE);
        // 1 left; the trader closes it and opens a new 0.8 long within the 15 s
        bank.set(ALICE, address(pool), 0);
        bank.set(ALICE, address(pool), 0.8e18);
        vm.warp(block.timestamp + 15);
        fireSchedule(d);
        assertEq(pool.calls(), 1);
        (,, int256 s) = _size(ALICE);
        assertEq(s, 0.8e18);
    }

    function test_aStarvedCallbackRevertsAndKeepsTheRetry() public {
        bank.set(ALICE, address(pool), 2e18);
        pool.setFill(5_000);
        uint256 d = due();
        fireStop(ALICE);
        pool.setFill(10_000);
        vm.warp(block.timestamp + 15);
        bytes32[] memory t = new bytes32[](2);
        t[0] = keccak256("Schedule(uint256)");
        t[1] = bytes32(d);
        vm.prank(PRECOMPILE);
        (bool ok,) = address(reactor).call{gas: 300_000}(
            abi.encodeWithSignature("onEvent(address,bytes32[],bytes)", PRECOMPILE, t, bytes(""))
        );
        assertFalse(ok, "too little gas: the whole callback reverts");
        (,, uint256 dep) = reactor.traders(ALICE);
        assertEq(dep, 1 ether - FEE, "no fee burned");
        assertEq(reactor.jobsAt(d).length, 1, "the job is still booked");
        fireSchedule(d);
        assertEq(pool.calls(), 2, "the real callback still closes");
    }

    function test_unwatchDropsBookedRetries() public {
        bank.set(ALICE, address(pool), 2e18);
        pool.setFill(5_000);
        uint256 d = due();
        fireStop(ALICE);
        reactor.unwatch(REGISTRY);
        vm.warp(block.timestamp + 15);
        fireSchedule(d);
        assertEq(pool.calls(), 1);
    }

    function test_aFailingBankReadDoesNotRevertTheCallback() public {
        bank.set(ALICE, address(pool), 2e18);
        bank.setBroken(true);
        fireStop(ALICE);
        assertEq(pool.calls(), 0);
        (,, uint256 dep) = reactor.traders(ALICE);
        assertEq(dep, 1 ether, "no fee without an attempt");
    }

    function test_theSameStopEventTwiceIsHandledOnce() public {
        bank.set(ALICE, address(pool), 2e18);
        pool.setFill(5_000);
        bytes32[] memory t = stopTopics(ALICE);
        vm.prank(PRECOMPILE);
        reactor.onEvent(REGISTRY, t, "");
        // a second subscription someone else pointed at this handler delivers it again
        vm.prank(PRECOMPILE);
        reactor.onEvent(REGISTRY, t, "");
        assertEq(pool.calls(), 1);
        (,, uint256 dep) = reactor.traders(ALICE);
        assertEq(dep, 1 ether - FEE, "charged once");
        (,, uint8 attempts,,) = reactor.pending(ALICE, address(pool));
        assertEq(attempts, 1, "the retry count was not reset");
    }

    function test_anOrderThatEatsTheGasStillLeavesTheRetry() public {
        bank.set(ALICE, address(pool), 2e18);
        pool.setBurn(1_000_000); // the pool burns every bit of gas it gets
        uint256 d = due();
        bytes32[] memory t = stopTopics(ALICE);
        vm.prank(PRECOMPILE);
        (bool ok,) = address(reactor).call{gas: 2_000_000}(
            abi.encodeWithSignature("onEvent(address,bytes32[],bytes)", REGISTRY, t, bytes(""))
        );
        assertTrue(ok, "the callback never reverts after an order was tried");
        (,,, uint64 dueMs,) = reactor.pending(ALICE, address(pool));
        assertEq(dueMs, d, "the order was capped, so the retry could still be booked");
        pool.setBurn(0);
        vm.warp(block.timestamp + 15);
        fireSchedule(d);
        assertEq(pool.calls(), 1);
        assertEq(pool.lastQty(), 2e18);
    }

    function test_aStarvedStopDeliveryDoesNotUseUpTheStop() public {
        bank.set(ALICE, address(pool), 2e18);
        bytes32[] memory t = stopTopics(ALICE);
        vm.prank(PRECOMPILE);
        (bool ok,) = address(reactor).call{gas: 500_000}(
            abi.encodeWithSignature("onEvent(address,bytes32[],bytes)", REGISTRY, t, bytes(""))
        );
        assertFalse(ok);
        assertFalse(reactor.handledStop(keccak256(abi.encode(REGISTRY, t[1], t[2]))));
        vm.prank(PRECOMPILE);
        reactor.onEvent(REGISTRY, t, "");
        assertEq(pool.calls(), 1, "the real delivery still closes");
    }

    function test_oneJobThatFailsDoesNotBlockTheOthers() public {
        pool.setFill(5_000);
        vm.prank(BOB);
        reactor.register{value: 1 ether}(200);
        bank.set(ALICE, address(pool), 2e18);
        bank.set(BOB, address(pool), 2e18);
        uint256 d = due();
        fireStop(ALICE);
        fireStop(BOB);
        assertEq(reactor.jobsAt(d).length, 2);
        // Alice's retry runs into a pool that burns all its gas; Bob's must still close.
        pool.setFill(10_000);
        vm.warp(block.timestamp + 15);
        pool.setBurnFor(ALICE, 1_000_000);
        fireSchedule(d);
        (,, int256 bobLeft) = _sizeOf(BOB);
        assertEq(bobLeft, 0, "Bob closed");
    }

    function test_aRetryJobThatRevertsIsBookedAgain() public {
        bank.set(ALICE, address(pool), 2e18);
        pool.setFill(5_000);
        uint256 d = due();
        fireStop(ALICE);
        vm.warp(block.timestamp + 15);
        uint256 d2 = due();
        // Alice's job call fails as a whole this time
        vm.mockCallRevert(
            address(reactor),
            abi.encodeWithSelector(StopCheckReactorV2.runJob.selector, ALICE, address(pool), d),
            "boom"
        );
        fireSchedule(d);
        vm.clearMockedCalls();
        (,, uint8 attempts, uint64 dueMs,) = reactor.pending(ALICE, address(pool));
        assertEq(dueMs, d2, "booked again, not lost");
        assertEq(attempts, 2, "and counted as an attempt");
        pool.setFill(10_000);
        vm.warp(block.timestamp + 15);
        fireSchedule(d2);
        assertEq(pool.calls(), 2);
        (,, int256 left) = _size(ALICE);
        assertEq(left, 0);
    }

    function test_aZeroSellLimitIsNeverSent() public {
        // mark below one tick: 0.0005 with a 0.001 tick rounds the sell limit down to 0
        vm.store(address(pool), bytes32(uint256(1)), bytes32(uint256(0.0005e18)));
        bank.set(ALICE, address(pool), 2e18);
        fireStop(ALICE);
        assertEq(pool.calls(), 0);
    }

    function test_aRetryIsDroppedAfterUnregister() public {
        bank.set(ALICE, address(pool), 2e18);
        pool.setFill(5_000);
        uint256 d = due();
        fireStop(ALICE);
        vm.prank(ALICE);
        reactor.unregister();
        fireSchedule(d);
        assertEq(pool.calls(), 1);
    }

    function test_aNewStopReplacesAnOldRetry() public {
        bank.set(ALICE, address(pool), 2e18);
        pool.setFill(5_000);
        uint256 d1 = due();
        fireStop(ALICE);
        vm.warp(block.timestamp + 5);
        uint256 d2 = due();
        fireStop(ALICE); // a second stop on the same pool before the first retry
        uint256 callsAfterStops = pool.calls();
        fireSchedule(d1);
        assertEq(pool.calls(), callsAfterStops, "the stale retry does nothing");
        fireSchedule(d2);
        assertEq(pool.calls(), callsAfterStops + 1);
    }

    function test_aScheduleThatCannotBeBookedDoesNotRevertTheClose() public {
        bank.set(ALICE, address(pool), 2e18);
        pool.setFill(5_000);
        pc.setFailSubscribe(true);
        fireStop(ALICE);
        assertEq(pool.calls(), 1, "the first close still went out");
        (,,, uint64 dueMs,) = reactor.pending(ALICE, address(pool));
        assertEq(dueMs, 0);
    }

    function test_manyRetriesInOneMillisecondSpreadOut() public {
        address[5] memory who = [address(0x101), address(0x102), address(0x103), address(0x104), address(0x105)];
        pool.setFill(5_000);
        for (uint256 i = 0; i < who.length; i++) {
            vm.deal(who[i], 1 ether);
            vm.prank(who[i]);
            reactor.register{value: 1 ether}(200);
            bank.set(who[i], address(pool), 2e18);
            fireStop(who[i]);
        }
        assertEq(reactor.jobsAt(due()).length, 4);
        assertEq(reactor.jobsAt(due() + 1).length, 1);
    }

    function test_otherOwnersAndEventsAreIgnored() public {
        bank.set(BOB, address(pool), 2e18);
        fireStop(BOB);
        bytes32[] memory t = stopTopics(ALICE);
        t[0] = keccak256("PendingOrderTriggered(uint128,bool,uint8,uint128)");
        bank.set(ALICE, address(pool), 2e18);
        vm.prank(PRECOMPILE);
        reactor.onEvent(REGISTRY, t, "");
        vm.prank(PRECOMPILE);
        reactor.onEvent(address(0xDEAD), stopTopics(ALICE), "");
        assertEq(pool.calls(), 0);
    }

    function test_badConfigIsRefused() public {
        vm.expectRevert(StopCheckReactorV2.BadConfig.selector);
        new StopCheckReactorV2(address(bank), FEE, 1_000, 3_000_000, MIN_GAS);
        vm.expectRevert(StopCheckReactorV2.BadConfig.selector);
        new StopCheckReactorV2(address(bank), FEE, DELAY, 0, MIN_GAS);
        // four retries of MIN_GAS each must fit in one retry callback
        vm.expectRevert(StopCheckReactorV2.BadConfig.selector);
        new StopCheckReactorV2(address(bank), FEE, DELAY, uint64(4 * (MIN_GAS + 1_400_000) + 300_000 - 1), MIN_GAS);
        // a stop subscription with less gas than one attempt is refused
        vm.expectRevert(StopCheckReactorV2.BadConfig.selector);
        reactor.watch(address(0x2), address(pool), TICK, uint64(MIN_GAS + 1_000_000 - 1), 0);
    }

    function testFuzz_neverMoreThanThePositionAndAlwaysOpposite(int128 size, uint96 mark, uint16 fill) public {
        // below ~1.02 ticks the 2% sell limit rounds to 0 and is never sent (own test)
        vm.assume(size != 0 && size > -1e30 && size < 1e30 && mark >= 2e15);
        fill = uint16(bound(fill, 0, 10_000));
        pool.setFill(fill);
        vm.store(address(pool), bytes32(uint256(1)), bytes32(uint256(mark))); // slot 1: mark
        bank.set(ALICE, address(pool), size);
        uint256 d = due();
        fireStop(ALICE);
        uint256 abs = uint256(uint128(size < 0 ? -size : size));
        assertEq(pool.lastQty(), abs);
        assertEq(pool.lastIsBid(), size < 0);
        assertEq(pool.lastPrice() % TICK, 0);
        if (size > 0) assertLe(pool.lastPrice(), mark);
        else assertGe(pool.lastPrice(), mark);
        // The retry, if any, is never bigger than what was left and never on the other side.
        (, , int256 left) = _size(ALICE);
        if (left != 0) {
            fireSchedule(d);
            assertLe(pool.lastQty(), uint256(left < 0 ? -left : left));
            assertEq(pool.lastIsBid(), size < 0);
        }
    }

    function _sizeOf(address a) internal view returns (uint256, uint256, int256) {
        return _size(a);
    }

    function _size(address a) internal view returns (uint256, uint256, int256) {
        (int128 s,,,) = bank.getPosition(a, address(pool));
        return (0, 0, int256(s));
    }
}
