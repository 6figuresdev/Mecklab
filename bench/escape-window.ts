/**
 * MeckLab benchmark: escape window with the reactive contract.
 * For each run: freeze a fresh address on the source chain, then measure how long until the destination token
 * reports the mirrored block (a `Mirrored` event emitted by the Reactive callback).
 * A run that fails for ANY reason (RPC error, timeout) is recorded as failed, never dropped.
 *
 * Env: PRIVATE_KEY (issuer), SRC_RPC, DST_RPC (each may be a comma-separated list of fallback URLs),
 *      SRC_CHAIN_ID, DST_CHAIN_ID, SRC_TOKEN, DST_TOKEN,
 *      RUNS (50), POLL_MS (250), TIMEOUT_MS (60000), OUT (bench/out/reactive.csv)
 */
import { appendFileSync, mkdirSync, writeFileSync } from "node:fs";
import { dirname } from "node:path";
import { generatePrivateKey, privateKeyToAddress } from "viem/accounts";
import type { Address } from "viem";
import { CSV_HEADER, abi, clients, env, getBlockRetry, reason32, sleep, toCsv, type Row } from "./common.js";

const RUNS = Number(env("RUNS", "50"));
const POLL_MS = Number(env("POLL_MS", "250"));
const TIMEOUT_MS = Number(env("TIMEOUT_MS", "60000"));
const OUT = env("OUT", "bench/out/reactive.csv");
const MAX_CONSEC_FAIL = Number(env("MAX_CONSEC_FAIL", "4")); // stop early if the reactive path has clearly stopped (e.g. unfunded)
const srcToken = env("SRC_TOKEN") as Address;
const dstToken = env("DST_TOKEN") as Address;

const src = clients(Number(env("SRC_CHAIN_ID", "84532")), "src", env("SRC_RPC"));
const dst = clients(Number(env("DST_CHAIN_ID", "1301")), "dst", env("DST_RPC"));
const mirroredEvent = abi.find((x) => x.type === "event" && x.name === "Mirrored")! as any;

mkdirSync(dirname(OUT), { recursive: true });
writeFileSync(OUT, CSV_HEADER + "\n");

let consecutiveFails = 0;
for (let run = 1; run <= RUNS; run++) {
  const victim = privateKeyToAddress(generatePrivateKey());
  const row: Row = {
    run, victim, srcTx: "0x", dstTx: "0x", srcBlockTs: 0, dstBlockTs: 0, onchainS: -1, wallMs: -1, timedOut: true,
  };
  try {
    const dstFromBlock = await dst.pub.getBlockNumber();

    const srcTx = await src.wallet.writeContract({
      address: srcToken, abi, functionName: "blockAccount", args: [victim, reason32("BENCH")],
    });
    row.srcTx = srcTx;
    const srcReceipt = await src.pub.waitForTransactionReceipt({ hash: srcTx });
    const t0 = Date.now(); // freeze confirmation observed on the source chain
    const srcBlock = await getBlockRetry(src.pub, srcReceipt.blockNumber);
    row.srcBlockTs = Number(srcBlock.timestamp);

    while (Date.now() - t0 < TIMEOUT_MS) {
      let logs: any[] = [];
      try {
        logs = await dst.pub.getLogs({
          address: dstToken, event: mirroredEvent, args: { account: victim }, fromBlock: dstFromBlock, toBlock: "latest",
        });
      } catch {
        /* transient RPC error: keep polling */
      }
      const hit = logs.find((l: any) => l.args.blocked === true && l.args.applied === true);
      if (hit) {
        const wallMs = Date.now() - t0;
        const dstBlock = await getBlockRetry(dst.pub, hit.blockNumber!);
        row.dstTx = hit.transactionHash!;
        row.dstBlockTs = Number(dstBlock.timestamp);
        row.onchainS = row.dstBlockTs - row.srcBlockTs;
        row.wallMs = wallMs;
        row.timedOut = false;
        break;
      }
      await sleep(POLL_MS);
    }
    console.log(`run ${run}/${RUNS}: ${row.timedOut ? "TIMEOUT (no mirror within limit)" : `${row.wallMs} ms wall, ${row.onchainS} s on-chain`}  src=${srcTx}`);
  } catch (e: any) {
    console.log(`run ${run}/${RUNS}: FAILED (${String(e?.shortMessage ?? e?.message ?? e).slice(0, 140)})`);
    await sleep(5000);
  }
  appendFileSync(OUT, toCsv(row) + "\n");
  consecutiveFails = row.timedOut ? consecutiveFails + 1 : 0;
  if (consecutiveFails >= MAX_CONSEC_FAIL) {
    console.log(
      `\nSTOPPING: ${consecutiveFails} runs in a row got no mirror. The reactive path has stopped delivering.\n` +
        `Check: the reactive contract's lREACT balance and debt on Lasna, and the token's callback debt on the destination chain.`,
    );
    break;
  }
  await sleep(3000); // keep runs independent
}
console.log(`wrote ${OUT}`);
