// gapStep against a stand-in chain: no network, no key. Run with `npm test`.
import { test } from "node:test";
import assert from "node:assert/strict";
import { gapStep, newOwnerState } from "../src/gap.js";

const OWNER = "0x00000000000000000000000000000000000000aa" as const;
const market = { symbol: "BTC-PERP", info: { poolAddress: "0xpool", marginBank: "0xmb", baseDecimals: 0, minQuantity: "0" } };
const pos = (size: number, slQty: number | null) => ({
  symbol: "BTC-PERP",
  side: "long" as const,
  size,
  entry: 100,
  slCovered: slQty === null ? 0 : Math.min(1, slQty / size),
  tpCovered: 0,
  legs: slQty === null ? [] : [{ id: "7", kind: "SL" as const, triggerPrice: 90, quantity: slQty, wholePosition: false }],
});

/** A chain whose position, mark and stop history the test sets per cycle. */
function chain() {
  const c = {
    position: pos(4, 2) as ReturnType<typeof pos>,
    live: 4,
    mark: 80,
    fired: false,
    closes: [] as { fraction: number; expectSide?: string; filled: number }[],
    /** What the position is when closePosition reads it, if the stop fires in between. */
    atClose: undefined as number | undefined,
  };
  const ctx: any = {
    exchange: {
      client: {
        previewPerpClosePnl: async () => ({ closedQuantity: BigInt(c.live) }),
        listPerpStopOrders: async ({ status }: any) => (status === "TRIGGERED" && c.fired ? [{ orderIdRaw: "7" }] : []),
      },
    },
  };
  const deps = {
    read: async () => ({ positions: c.position.size > 0 ? [c.position] : [] }),
    market: async () => market as any,
    mark: async () => c.mark,
    close: async (_ctx: any, _m: any, _o: any, opts: any) => {
      const whole = c.atClose ?? c.live;
      const filled = Math.round(whole * opts.fraction * 1e6) / 1e6;
      c.closes.push({ fraction: opts.fraction, expectSide: opts.expectSide, filled });
      return { sent: true, filled: BigInt(Math.round(filled)) };
    },
  };
  return { c, ctx, deps };
}

const quiet = () => {};

test("a close always names the side it was decided for", async () => {
  const { c, ctx, deps } = chain();
  await gapStep({ ctx, owner: OWNER, state: newOwnerState(), live: true, cooldownMs: 0, log: quiet, deps });
  assert.equal(c.closes.length, 1);
  assert.equal(c.closes[0].expectSide, "long");
  assert.equal(c.closes[0].filled, 2);
});

test("a stop that fires between our read and the close: the rest is closed on the next cycle", async () => {
  const { c, ctx, deps } = chain();
  const state = newOwnerState();
  // Cycle 1: we read 4 (2 uncovered); the stop fires before closePosition reads, so it sees 2 and closes half of it.
  c.atClose = 2;
  await gapStep({ ctx, owner: OWNER, state, live: true, cooldownMs: 0, log: quiet, deps });
  assert.equal(c.closes[0].filled, 1);
  assert.ok(state.known.has("BTC-PERP"), "the gap must not be forgotten after a short close");
  // Cycle 2: 1 left, no stop leg any more, the stop is indexed as TRIGGERED.
  c.atClose = undefined;
  c.position = pos(1, null);
  c.live = 1;
  c.fired = true;
  await gapStep({ ctx, owner: OWNER, state, live: true, cooldownMs: 0, log: quiet, deps });
  assert.equal(c.closes.length, 2);
  assert.equal(c.closes[1].filled, 1);
  assert.equal(c.closes.reduce((s, x) => s + x.filled, 0), 2, "exactly the uncovered 2 closed in total");
  assert.equal(state.known.has("BTC-PERP"), false);
});

test("the size cap blocks a close, live or dry", async () => {
  for (const live of [true, false]) {
    const { c, ctx, deps } = chain();
    const lines: string[] = [];
    await gapStep({ ctx, owner: OWNER, state: newOwnerState(), live, cooldownMs: 0, log: (l) => lines.push(l), deps, maxCloseUsd: 100 });
    assert.equal(c.closes.length, 0); // 2 x 80 = 160 USDso > 100
    assert.ok(lines.some((l) => l.includes("over the size cap")));
  }
});

test("a dry run never closes, and nothing happens before the stop is crossed", async () => {
  const { c, ctx, deps } = chain();
  await gapStep({ ctx, owner: OWNER, state: newOwnerState(), live: false, cooldownMs: 0, log: quiet, deps });
  c.mark = 95;
  await gapStep({ ctx, owner: OWNER, state: newOwnerState(), live: true, cooldownMs: 0, log: quiet, deps });
  assert.equal(c.closes.length, 0);
});

test("after a short close, a position that grew is a new trade and is not closed", async () => {
  const { c, ctx, deps } = chain();
  const state = newOwnerState();
  c.atClose = 2;
  await gapStep({ ctx, owner: OWNER, state, live: true, cooldownMs: 0, log: quiet, deps });
  assert.equal(c.closes.length, 1);
  // The stop fired, then the trader opened a bigger long by hand.
  c.atClose = undefined;
  c.position = pos(10, null);
  c.live = 10;
  c.fired = true;
  await gapStep({ ctx, owner: OWNER, state, live: true, cooldownMs: 0, log: quiet, deps });
  assert.equal(c.closes.length, 1, "no close on the new position");
  assert.equal(state.known.has("BTC-PERP"), false);
});

test("a close that filled nothing is tried again, but not on a bigger new position", async () => {
  const { c, ctx, deps } = chain();
  const state = newOwnerState();
  deps.close = async (_a: any, _b: any, _c: any, opts: any) => {
    c.closes.push({ fraction: opts.fraction, expectSide: opts.expectSide, filled: 0 });
    return { sent: true, filled: 0n };
  };
  await gapStep({ ctx, owner: OWNER, state, live: true, cooldownMs: 0, log: quiet, deps });
  assert.equal(state.known.get("BTC-PERP")?.uncovered, 2, "the whole gap is kept");
  assert.equal(state.known.get("BTC-PERP")?.ceiling, 4);
  c.position = pos(10, null);
  c.live = 10;
  c.fired = true;
  await gapStep({ ctx, owner: OWNER, state, live: true, cooldownMs: 0, log: quiet, deps });
  assert.equal(c.closes.length, 1);
});
