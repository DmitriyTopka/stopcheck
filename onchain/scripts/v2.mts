// Deploy and run StopCheckReactorV2 (shared reactor with retries) on the testnet.
//
//   (cd onchain && forge build)   # the script reads the compiled contract from onchain/out
//   cd stopcheck && NETWORK=hideki DRY_RUN=false PRIVATE_KEY=0x... npx tsx onchain/scripts/v2.mts <step> [address]
//
// Steps, in order (each prints a transaction hash):
//   reclaim-v1 <v1>   stop the old per-account reactor on LINK and take its 33 STT back,
//                     so two contracts never close the same account
//   deploy            deploy V2 with 33 STT (32 is Somnia's minimum for a subscription owner)
//   watch <v2>        subscribe V2 to the LINK-PERP stop registry, for all owners
//   join <v2>         from the signing account: register with a 1 STT gas deposit (2% slippage)
//                     and grant V2 placeOrderFor on the LINK pool
//   status <v2>       read-only: deposit, pending retry, position
// Then set the trap with `npx tsx onchain/scripts/trap.mts` and wait for the stop.
//
// Testnet only: the script refuses any chain but 50383. The key is read from the
// environment and never printed.

import { createExchange, requireMarket } from "@dreamdex-bot-kit/perp-core";
import { privateKeyToAccount } from "viem/accounts";
import { createWalletClient, http, parseEther, toFunctionSelector, getAddress } from "viem";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

const TESTNET = 50383;
const SYMBOL = "LINK-PERP";
const FEE_PER_ATTEMPT = parseEther("0.05");
const RETRY_DELAY_MS = 15_000n;
// One attempt: the first contract used 910,631 gas for a whole close; V2 adds a second
// position read and a Schedule booking, so 1.5M per attempt plus 0.7M kept back after the order, and a full slot of four.
const MIN_ATTEMPT_GAS = 1_500_000n;
const RETRY_GAS = 12_000_000n; // >= 4 * (1.5M + 2 * 0.7M) + 0.3M, checked by the constructor
const STOP_GAS = 5_000_000n;
const FUNDING = parseEther("33");
const DEPOSIT = parseEther("1");
const SLIPPAGE_BPS = 200;

const step = process.argv[2] ?? "status";
const target = process.argv[3] ? getAddress(process.argv[3]) : undefined;

const artifact = JSON.parse(
  readFileSync(fileURLToPath(new URL("../out/StopCheckReactorV2.sol/StopCheckReactorV2.json", import.meta.url)), "utf8"),
);
const abi = artifact.abi;
const bytecode = artifact.bytecode.object as `0x${string}`;
const v1Abi = [
  { type: "function", name: "unwatch", stateMutability: "nonpayable", inputs: [{ type: "address" }], outputs: [] },
  { type: "function", name: "withdraw", stateMutability: "nonpayable", inputs: [{ type: "uint256" }], outputs: [] },
] as const;
const registryAbi = [
  {
    type: "function",
    name: "setOperatorApprovalForPool",
    stateMutability: "nonpayable",
    inputs: [{ type: "address" }, { type: "address" }, { type: "bytes4[]" }, { type: "bool" }],
    outputs: [],
  },
] as const;
const PLACE_ORDER_FOR = toFunctionSelector(
  "placeOrderFor(address,bool,uint64,uint256,uint256,uint64,uint8,uint8,address,uint96)",
);

const ctx = createExchange({ withSigner: true });
const ex: any = ctx.exchange;
const pub = ex.client.getViemClient();
const chainId = await pub.getChainId();
if (chainId !== TESTNET) {
  console.error(`refused: chain ${chainId}, this script is for the testnet (${TESTNET}) only`);
  process.exit(1);
}
const market = await requireMarket(ctx.exchange, SYMBOL);
const pool = market.info.poolAddress as `0x${string}`;
const registry = market.info.stopRegistry as `0x${string}`;
const bank = market.info.marginBank as `0x${string}`;
const tick = BigInt(market.info.tickSize ?? 0);
const account = privateKeyToAccount(process.env.PRIVATE_KEY as `0x${string}`);
const rpc: string | undefined = ctx.config.rpcUrl;
if (!rpc || !pub.chain) throw new Error("no RPC url or chain from the exchange client");
const wallet = createWalletClient({ account, chain: pub.chain, transport: http(rpc) });
console.log(`signer ${account.address} | ${SYMBOL} pool ${pool} | registry ${registry} | tick ${tick}`);

async function send(label: string, p: Promise<`0x${string}`>) {
  const hash = await p;
  const r = await pub.waitForTransactionReceipt({ hash });
  console.log(`${label}: ${r.status} ${hash}`);
  if (r.status !== "success") process.exit(1);
  return r;
}

function need(): `0x${string}` {
  if (!target) {
    console.error(`step ${step} needs the contract address`);
    process.exit(1);
  }
  return target;
}

if (step === "reclaim-v1") {
  const v1 = need();
  await send("v1 unwatch LINK", wallet.writeContract({ address: v1, abi: v1Abi, functionName: "unwatch", args: [registry] }));
  const bal = await pub.getBalance({ address: v1 });
  await send(`v1 withdraw ${Number(bal) / 1e18} STT`, wallet.writeContract({ address: v1, abi: v1Abi, functionName: "withdraw", args: [bal] }));
} else if (step === "deploy") {
  if (!tick) throw new Error("no tick size from the market");
  const hash = await wallet.deployContract({
    abi,
    bytecode,
    args: [bank, FEE_PER_ATTEMPT, RETRY_DELAY_MS, RETRY_GAS, MIN_ATTEMPT_GAS],
    value: FUNDING,
  });
  const r = await pub.waitForTransactionReceipt({ hash });
  console.log(`deploy: ${r.status} ${hash}\nStopCheckReactorV2 at ${r.contractAddress}`);
} else if (step === "watch") {
  const v2 = need();
  await send("watch LINK", wallet.writeContract({ address: v2, abi, functionName: "watch", args: [registry, pool, tick, STOP_GAS, 0n] }));
} else if (step === "join") {
  const v2 = need();
  await send("register", wallet.writeContract({ address: v2, abi, functionName: "register", args: [SLIPPAGE_BPS], value: DEPOSIT }));
  await send(
    "grant placeOrderFor on LINK",
    wallet.writeContract({
      address: ctx.config.operatorRegistry,
      abi: registryAbi,
      functionName: "setOperatorApprovalForPool",
      args: [pool, v2, [PLACE_ORDER_FOR], true],
    }),
  );
} else if (step === "status") {
  const v2 = need();
  const t: any = await pub.readContract({ address: v2, abi, functionName: "traders", args: [account.address] });
  const p: any = await pub.readContract({ address: v2, abi, functionName: "pending", args: [account.address, pool] });
  const closes = await pub.readContract({ address: v2, abi, functionName: "closes" });
  const bal = await pub.getBalance({ address: v2 });
  const pos: any = await pub.readContract({
    address: bank,
    abi: [{ type: "function", name: "getPosition", stateMutability: "view", inputs: [{ type: "address" }, { type: "address" }], outputs: [{ type: "int128" }, { type: "uint128" }, { type: "int256" }, { type: "uint64" }] }],
    functionName: "getPosition",
    args: [account.address, pool],
  });
  console.log(
    `active ${t[0]} slippage ${t[1]} bps deposit ${Number(t[2]) / 1e18} STT | pending retry due ${p[3]} attempts ${p[2]} | ` +
      `closes ${closes} | contract balance ${Number(bal) / 1e18} STT | position ${Number(pos[0]) / 1e18} LINK`,
  );
} else {
  console.error(`unknown step ${step}`);
  process.exit(1);
}
process.exit(0);
