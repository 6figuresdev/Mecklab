/** Usage: npx tsx bench/stats.ts bench/out/reactive.csv bench/out/keeper-1000.csv ...  -> bench/out/results.md */
import { readFileSync, writeFileSync } from "node:fs";
import { basename } from "node:path";
import { median, percentile } from "./common.js";

const files = process.argv.slice(2);
if (!files.length) throw new Error("pass one or more CSV files");

const rows: string[] = [];
for (const f of files) {
  const lines = readFileSync(f, "utf8").trim().split("\n").slice(1).filter(Boolean);
  const recs = lines.map((l) => l.split(","));
  const ok = recs.filter((r) => r[8] === "false");
  const wall = ok.map((r) => Number(r[7]));
  const onchain = ok.map((r) => Number(r[6]));
  const fmt = (n: number) => (Number.isFinite(n) ? n.toFixed(0) : "n/a");
  rows.push(
    `| ${basename(f, ".csv")} | ${recs.length} | ${recs.length - ok.length} | ${fmt(median(wall))} | ${fmt(percentile(wall, 95))} | ${fmt(Math.min(...wall))} | ${fmt(Math.max(...wall))} | ${median(onchain)} | ${percentile(onchain, 95)} |`,
  );
}
const md = [
  "| series | runs | failed/timeout | wall median (ms) | wall p95 (ms) | wall min | wall max | on-chain median (s) | on-chain p95 (s) |",
  "|---|---|---|---|---|---|---|---|---|",
  ...rows,
  "",
  "wall = freeze confirmation seen on the source chain -> enforcement confirmed on the destination chain.",
  "on-chain = destination block timestamp minus source block timestamp (1 s resolution). Failed or timed-out runs (including RPC errors) are counted, not hidden.",
].join("\n");
writeFileSync("bench/out/results.md", md + "\n");
console.log(md);
