// Which Somnia network StopCheck reads and the keeper trades on.
//
// SomniaX perps trade on Somnia Tokyo. Like the official bot kit, NETWORK picks
// one of its two networks:
//   NETWORK=testnet  Somnia Tokyo testnet, chain 50383 (the old Hideki testnet), the default
//   NETWORK=mainnet  Somnia Tokyo, chain 50321, real USDso margin and SOMI gas
// `hideki` and `tokyo` still work as the old names of the two.
//
// The browser page has no NETWORK; it reads `?network=` from its URL instead and
// stays on the testnet without it.

import { SOMNIA_HIDEKI_TESTNET_ADDRESSES, SOMNIA_TOKYO_ADDRESSES } from "@somnia-chain/markets-sdk";
import { hidekiTestnet, somniaTokyo } from "@somnia-chain/markets-sdk/chains";

export type Network = "testnet" | "mainnet";

export interface NetworkPreset {
  network: Network;
  label: string;
  chain: typeof hidekiTestnet | typeof somniaTokyo;
  chainId: number;
  rpc: string;
  ws: string;
  indexer: string;
  addresses: typeof SOMNIA_HIDEKI_TESTNET_ADDRESSES | typeof SOMNIA_TOKYO_ADDRESSES;
  explorer: string;
  /** The gas coin, which stop triggers are also paid in. */
  gas: "STT" | "SOMI";
}

export const PRESETS: Record<Network, NetworkPreset> = {
  testnet: {
    network: "testnet",
    label: "Somnia Tokyo testnet",
    chain: hidekiTestnet,
    chainId: 50383,
    rpc: "https://api.hideki2.infra.testnet.somnia.network",
    ws: "wss://api.hideki2.infra.testnet.somnia.network/ws",
    indexer: "https://hideki-dev.smk.somnia.host/v1/graphql",
    addresses: SOMNIA_HIDEKI_TESTNET_ADDRESSES,
    explorer: "https://explorer.testnet.somnia.network/tokyo",
    gas: "STT",
  },
  mainnet: {
    network: "mainnet",
    label: "Somnia Tokyo mainnet",
    chain: somniaTokyo,
    chainId: 50321,
    rpc: "https://api.tokyo.infra.mainnet.somnia.network",
    ws: "wss://api.tokyo.infra.mainnet.somnia.network/ws",
    indexer: "https://tokyo-prd.smk.somnia.host/v1/graphql",
    addresses: SOMNIA_TOKYO_ADDRESSES,
    explorer: "https://explorer.somnia.network/tokyo",
    gas: "SOMI",
  },
};

const ALIASES: Record<string, Network> = { hideki: "testnet", tokyo: "mainnet" };

/** The network a NETWORK value names, or an error listing the values that work. Blank is the testnet. */
export function resolveNetwork(value: string | null | undefined): Network {
  const raw = (value ?? "").trim().toLowerCase() || "testnet";
  const net = ALIASES[raw] ?? raw;
  if (net !== "testnet" && net !== "mainnet") {
    throw new Error(`NETWORK="${raw}" is not a StopCheck network. Use NETWORK=testnet (chain 50383) or NETWORK=mainnet (Somnia Tokyo, chain 50321).`);
  }
  return net;
}

function fromEnvironment(): string | undefined {
  const env = (globalThis as any).process?.env;
  if (env) return env.NETWORK;
  const search = (globalThis as any).location?.search;
  return search ? new URLSearchParams(search).get("network") ?? undefined : undefined;
}

let current: NetworkPreset | undefined;

/**
 * The preset for this run, read once. KEEPER_RPC (or perp-core's RPC_URL),
 * REACTIVITY_WS and INDEXER_URL override the endpoints, as before.
 */
export function net(): NetworkPreset {
  if (current) return current;
  const base = PRESETS[resolveNetwork(fromEnvironment())];
  const env = (globalThis as any).process?.env ?? {};
  current = {
    ...base,
    rpc: env.KEEPER_RPC || env.RPC_URL || base.rpc,
    ws: env.REACTIVITY_WS || base.ws,
    indexer: env.INDEXER_URL || base.indexer,
  };
  return current;
}
