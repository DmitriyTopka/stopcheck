// Gap keeper: closes the part of a position your stop loss does not cover.
//
// A trading key linked with "Link a bot" cannot arm stops for the account, so
// the keeper cannot fix a short stop by re-arming it. It watches instead. When
// the mark reaches the account's stop-loss trigger and that stop covers only
// part of the position, it closes the uncovered rest with a reduce order sent
// through placeOrderFor (perp-core's closePosition).
//
// Needs a dreamdex-bot-kit checkout next to this repo (see README).
//
//   OWNER_ADDRESS=<account> npx tsx src/keeper.ts                      # dry run, no key needed
//   PRIVATE_KEY=<linked trading key> OWNER_ADDRESS=<account> \
//     DRY_RUN=false npx tsx src/keeper.ts                              # live, testnet
//   NETWORK=mainnet ... DRY_RUN=false MAINNET_CONFIRM=yes \
//     KEEPER_MAX_CLOSE_USDSO=25 npx tsx src/keeper.ts                  # live, Somnia Tokyo mainnet
//
// Safe by default: nothing is sent unless DRY_RUN=false, and on mainnet also
// MAINNET_CONFIRM=yes (perp-core refuses otherwise). Every close is capped in
// size (KEEPER_MAX_CLOSE_USDSO) and the key's gas spend is capped (KEEPER_GAS_CAP_STT,
// counted in SOMI on mainnet).

import { createExchange, envNum, loadEnv, onStop, shutdown, sleep } from "@dreamdex-bot-kit/perp-core";
import { privateKeyToAccount } from "viem/accounts";
import { gapStep, newOwnerState } from "./gap.js";
import { net } from "./network.js";
import { createClient } from "./check.js";
import { canPlaceFor } from "./owners.js";

loadEnv();
const POLL_MS = envNum("KEEPER_POLL_MS", 10_000);
// After a close, give the chain and the indexer time to show it before acting
// on the same position again.
const COOLDOWN_MS = envNum("KEEPER_COOLDOWN_MS", 30_000);
// Stop for good once the bot key has spent this much gas since start, so a
// close that keeps failing cannot drain the key. The name is kept from the
// testnet days; on mainnet the amount is SOMI.
const GAS_CAP = envNum("KEEPER_GAS_CAP_STT", 1);
// The largest single close, in USDso at the mark. A bigger one is logged, not sent.
const MAX_CLOSE_USDSO = envNum("KEEPER_MAX_CLOSE_USDSO", 50);

async function balance(address: string): Promise<number> {
  const res = await fetch(net().rpc, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "eth_getBalance", params: [address, "latest"] }),
  });
  return Number(BigInt((await res.json()).result)) / 1e18;
}

async function rpcChainId(url: string): Promise<number> {
  const res = await fetch(url, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "eth_chainId", params: [] }),
  });
  return Number((await res.json()).result);
}

async function main(): Promise<void> {
  const n = net();
  // perp-core sends through RPC_URL; StopCheck reads through KEEPER_RPC. One
  // setting must not move only half of the keeper to another node.
  if (process.env.KEEPER_RPC && !process.env.RPC_URL) process.env.RPC_URL = process.env.KEEPER_RPC;
  // perp-core reads NETWORK too; both must name the same chain, or the keeper
  // would read one network and send on another. The RPC itself is asked as well.
  const rpcChain = await rpcChainId(n.rpc);
  if (rpcChain !== n.chainId) throw new Error(`the RPC ${new URL(n.rpc).host} is on chain ${rpcChain}, not ${n.chainId} (${n.label}).`);
  const key = (process.env.PRIVATE_KEY ?? "").trim();
  const dryRunEnv = (process.env.DRY_RUN ?? "").trim().toLowerCase();
  const wantLive = dryRunEnv === "false" || dryRunEnv === "0";
  const ctx = createExchange({ withSigner: wantLive });
  if (ctx.config.chainId !== n.chainId) {
    throw new Error(`perp-core is on chain ${ctx.config.chainId}, StopCheck on ${n.chainId}. Update the bot kit checkout (see README).`);
  }
  const live = !ctx.config.dryRun;
  const owner = (ctx.config.owner || (key ? ctx.exchange.walletAddress : undefined)) as `0x${string}` | undefined;
  if (!owner) throw new Error("Set OWNER_ADDRESS to the account to watch (and PRIVATE_KEY, its linked bot key, to close for it).");
  if (MAX_CLOSE_USDSO <= 0) throw new Error(`KEEPER_MAX_CLOSE_USDSO=${MAX_CLOSE_USDSO} would block every close. Use a positive amount.`);
  const stopped = onStop();
  const state = newOwnerState();
  const reader = createClient();

  const bot = key ? privateKeyToAccount(key as `0x${string}`).address : undefined;
  const startBalance = bot ? await balance(bot) : 0;

  console.log(
    `gap keeper for ${owner} on ${n.label} (chain ${n.chainId}) | poll ${POLL_MS / 1000}s | dry-run ${!live} | ` +
      `max close ${MAX_CLOSE_USDSO} USDso | ` +
      (bot ? `gas cap ${GAS_CAP} ${n.gas} from ${startBalance.toFixed(4)} on ${bot}` : "no key loaded, watching only"),
  );

  while (!stopped()) {
    // The per-account cycle lives in gap.ts so the hosted hub runs the same code.
    const result = await gapStep({
      ctx,
      owner,
      state,
      live,
      cooldownMs: COOLDOWN_MS,
      maxCloseUsd: MAX_CLOSE_USDSO,
      beforeSend: async (symbol, pool) => {
        if (!bot) return "stop";
        // An unlinked key would only send reverting transactions and burn gas.
        if (!(await canPlaceFor(reader, pool, owner, bot).catch(() => false))) {
          console.log(`${symbol}: the pool does not let ${bot} place orders for ${owner}; link the bot (Link a bot, Perps) first. Not sending.`);
          return "skip";
        }
        const spent = startBalance - (await balance(bot));
        if (spent >= GAS_CAP) {
          console.log(`gas cap reached: spent ${spent.toFixed(4)} ${n.gas}, stopping`);
          return "stop";
        }
        return "send";
      },
    });
    if (result === "stop") {
      await shutdown(ctx);
      return;
    }
    await sleep(POLL_MS, stopped);
  }
  await shutdown(ctx);
}

main().then(
  () => process.exit(0),
  (err) => {
    console.error(err instanceof Error ? err.message : err);
    process.exit(1);
  },
);
