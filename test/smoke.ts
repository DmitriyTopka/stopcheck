// Read-only check against a live network: markets list, one account read.
// `npm run smoke` runs it on the testnet and on mainnet. Sends nothing, needs no key.
import { checkAccount, createClient, listAllPerpMarkets } from "../src/check.js";
import { net } from "../src/network.js";

const n = net();
const client = createClient();
const markets = await listAllPerpMarkets((client as any).client);
if (!markets.length) throw new Error(`${n.label}: no perp markets listed`);
const res = await fetch(n.rpc, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "eth_chainId", params: [] }) });
const chainId = Number((await res.json()).result);
if (chainId !== n.chainId) throw new Error(`${n.label}: RPC is on chain ${chainId}, expected ${n.chainId}`);
const account = process.env.SMOKE_ACCOUNT ?? (n.network === "testnet" ? "0x84326a92162ece92ed257a31073fdd3a6599bf21" : "0x0000000000000000000000000000000000000001");
const report = await checkAccount(account as `0x${string}`, client as any);
console.log(`${n.label} (chain ${chainId}): ${markets.length} perp markets, ${account.slice(0, 8)}.. has ${report.positions.length} position(s): ok`);
process.exit(0);
