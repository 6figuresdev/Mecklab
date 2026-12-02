/**
 * Baseline: the conventional approach. An off-chain keeper bot watches the Blocked event on the source chain
 * and, when it sees it, submits its own blockAccount transaction on the destination chain with the issuer key.
 * Uses a SEPARATE token pair (no reactive contract), so the two benchmarks cannot interfere.
 *
 * KEEPER_TUNED=1 models a well-built bot: nonce, gas and fees are prepared in advance (no estimation round trips).
 * A run that fails for any reason is recorded as failed, never dropped.
 * Env: PRIVATE_KEY, SRC_RPC, DST_RPC (comma-separated fallbacks allowed), SRC_CHAIN_ID, DST_CHAIN_ID,
 *      SRC_TOKEN, DST_TOKEN (baseline pair), RUNS (50), KEEPER_POLL_MS (1000), KEEPER_TUNED (0), OUT
 */
import { appendFileSync, mkdirSync, writeFileSync } from "node:fs";
import { dirname } from "node:path";
import { generatePrivateKey, privateKeyToAddress } from "viem/accounts";
import type { Address } from "viem";
import { CSV_HEADER, abi, clients, env, getBlockRetry, reason32, sleep, toCsv, type Row } from "./common.js";

const RUNS = Number(env("RUNS", "50"));
const POLL_MS = Number(env("KEEPER_POLL_MS", "1000"));
const TUNED = env("KEEPER_TUNED", "0") === "1";
const OUT = env("OUT", `bench/out/keeper-${POLL_MS}${TUNED ? "-tuned" : ""}.csv`);
const srcToken = env("SRC_TOKEN") as Address;
const dstToken = env("DST_TOKEN") as Address;

const src = clients(Number(env("SRC_CHAIN_ID", "84532")), "src", env("SRC_RPC"));
const dst = clients(Number(env("DST_CHAIN_ID", "1301")), "dst", env("DST_RPC"));
const blockedEvent = abi.find((x) => x.type === "event" && x.name === "Blocked")! as any;

const syncNonce = () => dst.pub.getTransactionCount({ address: dst.account.address, blockTag: "pending" });
let nonce = TUNED ? await syncNonce() : 0;
const fees = TUNED ? await dst.pub.estimateFeesPerGas() : undefined;

mkdirSync(dirname(OUT), { recursive: true });
writeFileSync(OUT, CSV_HEADER + "\n");

for (let run = 1; run <= RUNS; run++) {
  const victim = privateKeyToAddress(generatePrivateKey());
  const row: Row = {
    run, victim, srcTx: "0x", dstTx: "0x", srcBlockTs: 0, dstBlockTs: 0, onchainS: -1, wallMs: -1, timedOut: true,
  };
  try {
    const fromBlock = await src.pub.getBlockNumber();
    const srcTx = await src.wallet.writeContract({
      address: srcToken, abi, functionName: "blockAccount", args: [victim, reason32("BENCH")],
    });
    row.srcTx = srcTx;
    const srcReceipt = await src.pub.waitForTransactionReceipt({ hash: srcTx });
    const t0 = Date.now(); // same definition as the reactive benchmark
    const srcBlock = await getBlockRetry(src.pub, srcReceipt.blockNumber);
    row.srcBlockTs = Number(srcBlock.timestamp);

    // --- the keeper: poll for the event, then forward it ---
    let seen = false;
    while (!seen) {
      try {
        const logs = await src.pub.getLogs({
          address: srcToken, event: blockedEvent, args: { account: victim }, fromBlock, toBlock: "latest",
        });
        seen = logs.length > 0;
      } catch {
        /* transient RPC error: keep polling */
      }
      if (!seen) await sleep(POLL_MS);
      if (Date.now() - t0 > 90_000) throw new Error("keeper never saw the Blocked event");
    }
    const dstTx = await dst.wallet.writeContract({
      address: dstToken, abi, functionName: "blockAccount", args: [victim, reason32("BENCH")],
      ...(TUNED
        ? { nonce: nonce++, gas: 120_000n, maxFeePerGas: fees!.maxFeePerGas! * 2n, maxPriorityFeePerGas: fees!.maxPriorityFeePerGas! }
        : {}),
    });
    const dstReceipt = await dst.pub.waitForTransactionReceipt({ hash: dstTx });
    const wallMs = Date.now() - t0;
    const dstBlock = await getBlockRetry(dst.pub, dstReceipt.blockNumber);

    row.dstTx = dstTx;
    row.dstBlockTs = Number(dstBlock.timestamp);
    row.onchainS = row.dstBlockTs - row.srcBlockTs;
    row.wallMs = wallMs;
    row.timedOut = false;
    console.log(`run ${run}/${RUNS}: ${wallMs} ms wall, ${row.onchainS} s on-chain (keeper poll ${POLL_MS} ms${TUNED ? ", tuned" : ""})`);
  } catch (e: any) {
    console.log(`run ${run}/${RUNS}: FAILED (${String(e?.shortMessage ?? e?.message ?? e).slice(0, 140)})`);
    if (TUNED) nonce = await syncNonce().catch(() => nonce); // a failed send must not desync the prepared nonce
    await sleep(5000);
  }
  appendFileSync(OUT, toCsv(row) + "\n");
  await sleep(3000);
}
console.log(`wrote ${OUT}`);
