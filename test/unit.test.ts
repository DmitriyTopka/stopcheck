// Offline tests: no network, no key. Run with `npm test`.
import { test } from "node:test";
import assert from "node:assert/strict";
import { PRESETS, resolveNetwork } from "../src/network.js";
import { gapOf, overSizeCap } from "../src/gap.js";

test("NETWORK names", () => {
  assert.equal(resolveNetwork(undefined), "testnet");
  assert.equal(resolveNetwork(""), "testnet");
  assert.equal(resolveNetwork("hideki"), "testnet");
  assert.equal(resolveNetwork(" Mainnet "), "mainnet");
  assert.equal(resolveNetwork("tokyo"), "mainnet");
  assert.throws(() => resolveNetwork("main"), /not a StopCheck network/);
  assert.throws(() => resolveNetwork("shannon"), /not a StopCheck network/);
});

test("presets match the SDK chains and carry the perp contracts", () => {
  for (const p of Object.values(PRESETS)) assert.equal(p.chain.id, p.chainId, p.network);
  assert.equal(PRESETS.testnet.chainId, 50383);
  assert.equal(PRESETS.mainnet.chainId, 50321);
  assert.equal(PRESETS.mainnet.gas, "SOMI");
  const main = PRESETS.mainnet.addresses as Record<string, string>;
  assert.match(main.perpPoolFactory, /^0x[0-9a-fA-F]{40}$/);
  assert.match(main.operatorPermissionsRegistry, /^0x[0-9a-fA-F]{40}$/);
});

const leg = (id: string, kind: "TP" | "SL", triggerPrice: number) => ({ id, kind, triggerPrice, quantity: 0, wholePosition: false });

test("gapOf: a half stop leaves half uncovered, at the stop that fires first", () => {
  const long: any = { symbol: "BTC-PERP", side: "long", size: 0.00036, slCovered: 0.5, legs: [leg("1", "SL", 35000), leg("2", "SL", 34000), leg("3", "TP", 90000)] };
  const g = gapOf(long)!;
  assert.equal(g.uncovered, 0.00018);
  assert.equal(g.trigger, 35000);
  assert.deepEqual(g.slIds, ["1", "2"]);
  const short: any = { ...long, side: "short", legs: [leg("1", "SL", 50000), leg("2", "SL", 52000)] };
  assert.equal(gapOf(short)!.trigger, 50000);
});

test("gapOf: no gap when the stop covers everything or there is no stop", () => {
  assert.equal(gapOf({ symbol: "X", side: "long", size: 1, slCovered: 1, legs: [leg("1", "SL", 1)] } as any), undefined);
  assert.equal(gapOf({ symbol: "X", side: "long", size: 1, slCovered: 0, legs: [] } as any), undefined);
});

test("size cap", () => {
  assert.equal(overSizeCap(0.0002, 90000, 50), false); // 18 USDso
  assert.equal(overSizeCap(0.001, 90000, 50), true); // 90 USDso
  assert.equal(overSizeCap(1, 50, 50), false); // exactly the cap is allowed
  assert.equal(overSizeCap(1, 1e9, undefined), false); // no cap configured
  assert.equal(overSizeCap(NaN, 90000, 50), true); // a size that cannot be read is never sent
});
