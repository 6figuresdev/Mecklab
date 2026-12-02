# MeckLab

**Freeze once, frozen everywhere, before the money gets out.**
Cross-chain compliance for a regulated stablecoin, enforced by one reactive contract on Reactive Omni.
Reactive Omni Buildathon, *Every Second Counts* track. Chains: Base Sepolia + Unichain Sepolia, with the reactive contract on Lasna.

Repository: https://github.com/6figuresdev/Mecklab | Evidence page: `dashboard/index.html` (static, deploy with the Vercel root directory set to `dashboard`) | Contracts and transactions: see below.

## The problem
A stablecoin issuer can blocklist an address, but every chain's deployment keeps its own list. A freeze on one chain does
not reach the others until someone propagates it, and money already crossing a bridge when the freeze lands escapes.
MeckLab turns the issuer's freeze into one event that is enforced on every chain within seconds, including for funds in flight.

## What it does
`MeckReactive` (on Lasna) watches the issuer's token and bridge on every registered chain. In the same reactive
transaction as the freeze it observes, it:

| Situation | Reaction |
|---|---|
| Issuer blocks an address on chain A | **Mirror**: block it on every other chain |
| The address has a transfer burned at the source but not yet minted | **Quarantine**: the destination bridge holds it instead of minting |
| The address's transfer already landed | **Taint**: block the recipient on the destination chain and flag it for onward bridging |
| A flagged address bridges out on a chain the mirror has not reached yet | Quarantine immediately |
| Issuer unblocks | Unblock everywhere (newest decision wins; an exact tie resolves to BLOCKED) |

```
Base Sepolia                    Lasna                          Unichain Sepolia
MeckToken  --Blocked------->  MeckReactive  --callback------->  MeckToken.mirror()
MeckBridge --BridgeOut----->  (state: flags,  --callback------->  MeckBridge.quarantine()
MeckBridge <--BridgeIn-----   in-flight list) --callback------->  MeckToken.mirror(taint)
```

Design points:
- `Blocked`/`Unblocked` are primary issuer events; applying a synced state emits a different event (`Mirrored`), so a mirror can never echo back.
- All decisions live in the reactive contract; destination contracts only apply authenticated callbacks (callback proxy + reactive contract address).
- Replay guard per origin log, newest-decision-wins ordering, fail-safe tie-break to BLOCKED.

## Deployed (testnets)
| Contract | Chain | Address |
|---|---|---|
| MeckReactive | Lasna (5318007) | `0x8CC72D0d04EB94a8EB3662f0f90973414257B97D` |
| MeckToken | Base Sepolia (84532) | `0x8CC72D0d04EB94a8EB3662f0f90973414257B97D` |
| MeckBridge | Base Sepolia (84532) | `0xAf87eb367aC92a38eBE12162Df330A56C25928e8` |
| MeckToken | Unichain Sepolia (1301) | `0x8CC72D0d04EB94a8EB3662f0f90973414257B97D` |
| MeckBridge | Unichain Sepolia (1301) | `0xAf87eb367aC92a38eBE12162Df330A56C25928e8` |
| Baseline token (no reactive contract) | Base / Unichain | `0x639c5A0ad24864b230E432631f4467694b1a66D3` / `0x63b3904e103795D0Cbe0E603610f10e0DA8E1149` |

(The same address appears on three chains because the same wallet deployed at the same transaction count.)
Reactscan (all reactive activity of the reactive contract is public):
- Contract: https://lasna.reactscan.net/address/0x8CC72D0d04EB94a8EB3662f0f90973414257B97D
- Reactive executions (111 at the time of the benchmark runs): https://lasna.reactscan.net/address/0x8CC72D0d04EB94a8EB3662f0f90973414257B97D?screen=reactive_executions
- Callbacks to the destination chains (103): https://lasna.reactscan.net/address/0x8CC72D0d04EB94a8EB3662f0f90973414257B97D?screen=callbacks
- Subscriptions (10: five events on each of two chains): https://lasna.reactscan.net/address/0x8CC72D0d04EB94a8EB3662f0f90973414257B97D?screen=subscriptions
- Subscription setup transactions (`register` for Base, then Unichain): [0x9d2381…a42546](https://lasna.reactscan.net/tx/0x9d238137a033fa0ab9ff5e3dfe259958bc5729cf363c7c729d6e1c7800a42546), [0x48cd2b…3364c8](https://lasna.reactscan.net/tx/0x48cd2b2182492cc5166ce0372560103e2a171e228f9091d18a5b9c43cc3364c8)

The counts grow with every freeze; every benchmark run and demo above shows up there. Each run's destination-chain callback transaction is in the `dstTx` column of the CSVs.

## Results (real testnets, public RPCs, 50 runs per method)
Each run freezes a fresh address on Base Sepolia and measures until Unichain Sepolia enforces it.
Raw per-run data, including every transaction hash, is in `bench/out/*.csv`.

| method | ok / failed | wall median | wall p95 | slowest | block-time median | block-time p95 |
|---|---|---|---|---|---|---|
| **Reactive (MeckLab)** | 50 / 0 | 3.7 s | 4.8 s | 4.9 s | 2 s | 3 s |
| Keeper bot, tuned (100 ms poll, prepared nonce and gas) | 49 / 1 | 3.2 s | 4.7 s | 8.5 s | 3 s | 4 s |
| Keeper bot, basic (1 s poll) | 50 / 0 | 3.6 s | 13.1 s | 16.7 s | 4 s | 14 s |

How to read it, honestly: a well-built keeper bot is about as fast as Reactive at the median (by wall clock it is
about 0.5 s faster; by block timestamps, which have 1 s resolution, Reactive is about 1 s faster). Reactive is much steadier than a
basic keeper, needs no server, key-hosting or uptime, and is the only method here that also handles money in flight (below).
`wall` = freeze confirmation seen on Base to enforcement confirmed on Unichain, measured by the client; `block time` =
destination block timestamp minus source block timestamp. An earlier reactive series was interrupted when the reactive
contract ran out of funds (about 0.019 lREACT is spent per freeze, and Lasna stops delivering events to a contract in debt); it was refunded and rerun in full.

### Money in flight (real testnets)
| Scenario | Outcome | Transactions |
|---|---|---|
| **Quarantine**: attacker bridges 500,000 mUSD out of Base, issuer freezes before delivery | Transfer **held** on Unichain, recipient received nothing | bridge out `0x4295fabe51f22d3f29769dc49a76cfa93c4fbf712ebc6e28ba8c9e418a915b07`, freeze `0xfaa5bb24c60aa5c417642159b56aa99c1da6c06c1d5d425210dc64f91316da67`, delivery attempt `0x0b7f924e967eab1ea5b792ce5ec4f99b81ebf7ce62f58de97ac81fe1b9809369` |
| **Taint**: money already landed on Unichain, then the issuer freezes | Recipient **blocked** on Unichain 4.0 s after the freeze confirmed | bridge out `0x07a6161494abd4e1e0abbac5a52f84425501f70efc0ce2d87ca4b06ce31378c1`, delivered `0x4bbdc06ed0a26de5e4daa948d40fc894b50019de829f600e4704f7c5fa9d2abb`, freeze `0xd7d14ec197fff5fd967f5a4a71fb01baf29174c57867fe969bed11c060326b93` |

Full output: `bench/out/inflight-demo.json`. Note: a balance read right after delivery can return stale data from a public RPC that is one
block behind; the demo therefore confirms delivery from the `BridgeIn` event in the delivery receipt.

## Tests
```
git clone --recurse-submodules https://github.com/6figuresdev/Mecklab && cd Mecklab
forge test
```
If you cloned without submodules: `forge install foundry-rs/forge-std Reactive-Network/reactive-lib-omni`.
20 tests: blocklist rules, mirror and unfreeze, echo-proofing, replay guard, authentication, stale-state ordering, a fuzz test that
both chains converge to the newest decision under any delivery order, in-flight quarantine, taint-follow, late bridge-out from a flagged
sender, lookback window, and a gas check (worst-case freeze with five callbacks: about 145k gas of MeckLab logic, excluding the cost
of requesting callbacks).

## Reproduce
```
cp .env.example .env     # testnet key + RPC urls (SRC_RPC and DST_RPC accept comma-separated fallbacks)
npm install
SRC_TOKEN=<base token> DST_TOKEN=<unichain token> RUNS=50 npm run bench:reactive
SRC_TOKEN=<base baseline> DST_TOKEN=<unichain baseline> KEEPER_POLL_MS=1000 npm run bench:keeper
SRC_TOKEN=<base baseline> DST_TOKEN=<unichain baseline> KEEPER_POLL_MS=100 KEEPER_TUNED=1 npm run bench:keeper
npm run bench:stats -- bench/out/reactive.csv bench/out/keeper-1000.csv bench/out/keeper-100-tuned.csv
npx tsx bench/inflight-demo.ts
bash demo/live-freeze.sh        # one live freeze on Base, timed until Unichain enforces it
```
Deploy: `script/DeployRC.s.sol` on Lasna, `script/DeployChain.s.sol` per chain, then call `register(chainId, token, bridge)` on the
reactive contract for each chain (`cast send`, because Foundry cannot simulate Lasna's system contract). Callback proxies used: Base Sepolia
`0x476F44b11F5C942c58f4c8E3d0300E5710743585`, Unichain Sepolia `0x775c9B990ADe401060B78D0e98684eEf8d2466C1`.
Fund each contract by sending native funds to its address; call `coverDebt()` if debt accrues. Lasna needs a priority fee of at least 1 gwei.

## Known limits
- Testnet only. The issuer contracts are ours: this is a design for multi-chain regulated issuers, not an integration with USDC or USDT.
- In-flight handling covers a sender's four most recent transfers inside a 300 s lookback; older movements are out of scope.
- Taint follows recipients and flags them for onward bridge-outs; it does not retroactively sweep a tainted recipient's history.
- Block timestamps have 1 s resolution; wall-clock figures include client and public-RPC latency.
- Cost: about 0.019 lREACT per freeze processed by the reactive contract.
- The in-flight demos are single real runs, not a statistical series.
