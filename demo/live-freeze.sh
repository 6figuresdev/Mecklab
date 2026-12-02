#!/usr/bin/env bash
# MeckLab live demo: freeze a fresh address on Base Sepolia and time how long Unichain Sepolia takes to enforce it.
# Needs .env with PRIVATE_KEY, BASE_RPC, UNI_RPC, BASE_TOKEN, UNI_TOKEN, RC (run from the repository root).
set -euo pipefail
[ -f .env ] && { set -a; . ./.env; set +a; }
for v in PRIVATE_KEY BASE_RPC UNI_RPC BASE_TOKEN UNI_TOKEN RC; do
  [ -n "${!v:-}" ] || { echo "Missing $v in .env"; exit 1; }
done

VICTIM="0x$(cast keccak "mecklab-demo-$(date +%s%N)-$RANDOM" | cut -c27-66)"
echo "Address to freeze: $VICTIM"
echo "Before: Base blocked? $(cast call "$BASE_TOKEN" 'isBlocked(address)(bool)' "$VICTIM" --rpc-url "$BASE_RPC")   Unichain blocked? $(cast call "$UNI_TOKEN" 'isBlocked(address)(bool)' "$VICTIM" --rpc-url "$UNI_RPC")"
echo
echo "Freezing on Base Sepolia..."
TX=$(cast send "$BASE_TOKEN" 'blockAccount(address,bytes32)' "$VICTIM" "$(cast format-bytes32-string DEMO)" \
  --rpc-url "$BASE_RPC" --private-key "$PRIVATE_KEY" --json | python3 -c 'import sys,json;print(json.load(sys.stdin)["transactionHash"])')
T0=$(date +%s.%N)
echo "Confirmed on Base: https://sepolia.basescan.org/tx/$TX"
echo "Waiting for Unichain..."

for i in $(seq 1 200); do
  R=$(cast call "$UNI_TOKEN" 'isBlocked(address)(bool)' "$VICTIM" --rpc-url "$UNI_RPC" 2>/dev/null || echo error)
  [ "$R" = "true" ] && break
  sleep 0.3
done
T1=$(date +%s.%N)

if [ "${R:-}" = "true" ]; then
  SECS=$(python3 -c "print(round($T1-$T0,1))")
  echo
  echo "BLOCKED on Unichain Sepolia ${SECS} s after the freeze was confirmed on Base. Enforced by the reactive contract, not by a bot."
else
  echo "Not enforced within 60 s. Check the reactive contract's balance and debt on Reactscan."
  exit 2
fi
echo
echo "Reactive activity: https://lasna.reactscan.net/address/$RC?screen=reactive_executions"
echo "Callbacks:         https://lasna.reactscan.net/address/$RC?screen=callbacks"
