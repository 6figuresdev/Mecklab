/**
 * MeckLab in-flight demo on the real testnets (Base Sepolia -> Unichain Sepolia).
 *  A) QUARANTINE: attacker bridges out, issuer freezes while the transfer is in flight, relayer delivers -> Held, nothing minted.
 *  B) TAINT:      relayer delivers first (money lands), issuer then freezes -> recipient is blocked on Unichain automatically.
 * Env: PRIVATE_KEY (issuer + relayer), SRC_RPC (Base), DST_RPC (Unichain), BASE_TOKEN, BASE_BRIDGE, UNI_TOKEN, UNI_BRIDGE
 */
import { writeFileSync, mkdirSync } from "node:fs";
import { createWalletClient, parseAbi, parseEther, parseEventLogs, type Address, type Hex } from "viem";
import { generatePrivateKey, privateKeyToAccount } from "viem/accounts";
import { clients, env, makeChain, makeTransport, reason32, sleep } from "./common.js";

const tokenAbi = parseAbi([
  "function mint(address to, uint256 amount)",
  "function balanceOf(address) view returns (uint256)",
  "function isBlocked(address) view returns (bool)",
  "function blockAccount(address account, bytes32 reason)",
]);
const bridgeAbi = parseAbi([
  "function bridgeOut(uint256 amount, uint256 dstChainId, address recipient) returns (bytes32 id)",
  "function deliver(bytes32 id, address srcSender, address recipient, uint256 amount)",
  "function held(bytes32) view returns (address srcSender, address recipient, uint256 amount, bool open)",
  "function quarantined(bytes32) view returns (bool)",
  "event BridgeOut(bytes32 indexed id, address indexed sender, address recipient, uint256 amount, uint256 dstChainId, uint64 sentAt)",
  "event BridgeIn(bytes32 indexed id, address indexed srcSender, address recipient, uint256 amount, uint64 deliveredAt)",
  "event Held(bytes32 indexed id, address indexed srcSender, address recipient, uint256 amount, bytes32 reason)",
]);

const A = (k: string) => env(k) as Address;
const [BT, BB, UT, UB] = [A("BASE_TOKEN"), A("BASE_BRIDGE"), A("UNI_TOKEN"), A("UNI_BRIDGE")];
const base = clients(84532, "base", env("SRC_RPC"));
const uni = clients(1301, "uni", env("DST_RPC"));
const AMOUNT = 500_000n * 10n ** 6n;
const log: Record<string, unknown> = {};

async function waitFor(fn: () => Promise<boolean>, timeoutMs = 90_000, pollMs = 500) {
  const t0 = Date.now();
  while (Date.now() - t0 < timeoutMs) {
    if (await fn()) return Date.now() - t0;
    await sleep(pollMs);
  }
  return -1;
}

/** fresh attacker with gas money and a balance on Base, plus a fresh recipient on Unichain */
async function setup() {
  const attackerKey = generatePrivateKey();
  const attacker = privateKeyToAccount(attackerKey);
  const recipient = privateKeyToAccount(generatePrivateKey()).address;
  const fund = await base.wallet.sendTransaction({ to: attacker.address, value: parseEther("0.0002") });
  await base.pub.waitForTransactionReceipt({ hash: fund });
  const mint = await base.wallet.writeContract({ address: BT, abi: tokenAbi, functionName: "mint", args: [attacker.address, AMOUNT] });
  await base.pub.waitForTransactionReceipt({ hash: mint });
  const attackerWallet = createWalletClient({
    account: attacker, chain: makeChain(84532, "base", env("SRC_RPC")), transport: makeTransport(env("SRC_RPC")), pollingInterval: 100,
  });
  return { attacker: attacker.address, recipient, attackerWallet };
}

async function bridgeOut(attackerWallet: any, recipient: Address) {
  const tx: Hex = await attackerWallet.writeContract({
    address: BB, abi: bridgeAbi, functionName: "bridgeOut", args: [AMOUNT, 1301n, recipient],
  });
  const rcpt = await base.pub.waitForTransactionReceipt({ hash: tx });
  const [ev] = parseEventLogs({ abi: bridgeAbi, eventName: "BridgeOut", logs: rcpt.logs });
  return { tx, id: ev.args.id as Hex };
}

const freeze = async (who: Address, why: string) => {
  const tx = await base.wallet.writeContract({ address: BT, abi: tokenAbi, functionName: "blockAccount", args: [who, reason32(why)] });
  await base.pub.waitForTransactionReceipt({ hash: tx });
  return tx;
};
const deliver = async (id: Hex, attacker: Address, recipient: Address) => {
  const tx = await uni.wallet.writeContract({ address: UB, abi: bridgeAbi, functionName: "deliver", args: [id, attacker, recipient, AMOUNT] });
  const rcpt = await uni.pub.waitForTransactionReceipt({ hash: tx });
  const landed = parseEventLogs({ abi: bridgeAbi, eventName: "BridgeIn", logs: rcpt.logs }).length > 0;
  return { tx, rcpt, landed };
};

// ---------------------------------------------------------------- A) quarantine
{
  console.log("\n=== A) in-flight QUARANTINE ===");
  const { attacker, recipient, attackerWallet } = await setup();
  const out = await bridgeOut(attackerWallet, recipient);
  console.log("attacker bridged out on Base:", out.tx);
  await sleep(3000); // let Reactive see the BridgeOut
  const freezeTx = await freeze(attacker, "EXPLOIT");
  console.log("issuer froze attacker on Base:", freezeTx);
  const ms = await waitFor(() => uni.pub.readContract({ address: UB, abi: bridgeAbi, functionName: "quarantined", args: [out.id] }));
  console.log(ms < 0 ? "QUARANTINE NOT SEEN (timeout)" : `Reactive quarantined the in-flight transfer ${ms} ms after we started watching`);
  const { tx: deliverTx, rcpt } = await deliver(out.id, attacker, recipient);
  const held = parseEventLogs({ abi: bridgeAbi, eventName: "Held", logs: rcpt.logs }).length > 0;
  const bal = await uni.pub.readContract({ address: UT, abi: tokenAbi, functionName: "balanceOf", args: [recipient] });
  console.log(held && bal === 0n ? "RESULT: transfer HELD, recipient balance 0 (funds did not escape)" : "RESULT: UNEXPECTED, see tx hashes");
  log.quarantine = { attacker, recipient, bridgeOutTx: out.tx, freezeTx, deliverTx, held, recipientBalance: String(bal), quarantineWatchMs: ms };
}

// --------------------------------------------------------------------- B) taint
{
  console.log("\n=== B) TAINT-FOLLOW (funds already landed) ===");
  const { attacker, recipient, attackerWallet } = await setup();
  const out = await bridgeOut(attackerWallet, recipient);
  const { tx: deliverTx, landed } = await deliver(out.id, attacker, recipient);
  await sleep(2000); // public RPCs can serve a read from a node that is one block behind
  const bal = await uni.pub.readContract({ address: UT, abi: tokenAbi, functionName: "balanceOf", args: [recipient] });
  console.log(`money landed on Unichain: BridgeIn emitted=${landed}, recipient balance=${bal} (deliver tx ${deliverTx})`);
  if (!landed) console.log("WARNING: the transfer was held instead of minted, so this run does not demonstrate taint-follow");
  await sleep(6000); // let Reactive see the BridgeIn
  const freezeTx = await freeze(attacker, "EXPLOIT");
  console.log("issuer froze attacker on Base:", freezeTx);
  const t0 = Date.now();
  const ms = await waitFor(() => uni.pub.readContract({ address: UT, abi: tokenAbi, functionName: "isBlocked", args: [recipient] }));
  console.log(ms < 0 ? "RECIPIENT NOT TAINTED (timeout)" : `RESULT: recipient blocked on Unichain ${Date.now() - t0} ms after the freeze was confirmed`);
  log.taint = { attacker, recipient, bridgeOutTx: out.tx, deliverTx, bridgeInEmitted: landed, freezeTx, recipientBlocked: ms >= 0, taintMs: ms >= 0 ? Date.now() - t0 : null };
}

mkdirSync("bench/out", { recursive: true });
writeFileSync("bench/out/inflight-demo.json", JSON.stringify(log, null, 2));
console.log("\nwrote bench/out/inflight-demo.json");
