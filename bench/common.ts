import { createPublicClient, createWalletClient, defineChain, fallback, http, parseAbi, toHex, type Address, type Hex } from "viem";
import { privateKeyToAccount } from "viem/accounts";

export const abi = parseAbi([
  "function blockAccount(address account, bytes32 reason)",
  "function isBlocked(address account) view returns (bool)",
  "event Blocked(address indexed account, uint64 stamp, bytes32 reason)",
  "event Mirrored(address indexed account, bool blocked, uint64 stamp, bytes32 reason, uint64 appliedAt, bool applied)",
]);

export function env(name: string, fallback?: string): string {
  const v = process.env[name] ?? fallback;
  if (v === undefined || v === "") throw new Error(`Missing env var ${name}`);
  return v;
}

/** `rpc` may be a comma-separated list; the first is preferred and the rest are used if it times out or errors. */
export function makeTransport(rpc: string) {
  const urls = rpc.split(",").map((u) => u.trim()).filter(Boolean);
  const mk = (u: string) => http(u, { timeout: 12_000, retryCount: 2, retryDelay: 400 });
  return urls.length > 1 ? fallback(urls.map(mk), { rank: false }) : mk(urls[0]);
}

export function makeChain(id: number, name: string, rpc: string) {
  return defineChain({
    id,
    name,
    nativeCurrency: { name: "ETH", symbol: "ETH", decimals: 18 },
    rpcUrls: { default: { http: [rpc.split(",")[0].trim()] } },
  });
}

export function clients(chainId: number, name: string, rpc: string) {
  const chain = makeChain(chainId, name, rpc);
  const account = privateKeyToAccount(env("PRIVATE_KEY") as Hex);
  // viem polls for receipts every 4 s by default, which would swamp a sub-second measurement.
  const pollingInterval = Number(process.env.RECEIPT_POLL_MS ?? "100");
  const transport = makeTransport(rpc);
  const pub = createPublicClient({ chain, transport, pollingInterval });
  const wallet = createWalletClient({ account, chain, transport, pollingInterval });
  return { pub, wallet, account };
}

export const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
export const reason32 = (s: string) => toHex(s, { size: 32 });

export function median(xs: number[]): number {
  const s = [...xs].sort((a, b) => a - b);
  const m = Math.floor(s.length / 2);
  return s.length % 2 ? s[m] : (s[m - 1] + s[m]) / 2;
}

export function percentile(xs: number[], p: number): number {
  const s = [...xs].sort((a, b) => a - b);
  const idx = Math.min(s.length - 1, Math.ceil((p / 100) * s.length) - 1);
  return s[Math.max(0, idx)];
}

export type Row = {
  run: number;
  victim: Address;
  srcTx: Hex;
  dstTx: Hex;
  srcBlockTs: number;
  dstBlockTs: number;
  onchainS: number; // destination block time - source block time (1 s resolution)
  wallMs: number; // wall clock: freeze confirmation seen on source -> enforcement confirmed on destination
  timedOut: boolean;
};

export const CSV_HEADER = "run,victim,srcTx,dstTx,srcBlockTs,dstBlockTs,onchainS,wallMs,timedOut";
export const toCsv = (r: Row) =>
  [r.run, r.victim, r.srcTx, r.dstTx, r.srcBlockTs, r.dstBlockTs, r.onchainS, r.wallMs, r.timedOut].join(",");

/** Public RPCs sit behind load balancers: a receipt can be served by one node and the next request by a node a block behind. */
export async function getBlockRetry(pub: any, blockNumber: bigint, tries = 40, delayMs = 250) {
  let last: unknown;
  for (let i = 0; i < tries; i++) {
    try {
      return await pub.getBlock({ blockNumber });
    } catch (e) {
      last = e;
      await sleep(delayMs);
    }
  }
  throw last;
}
