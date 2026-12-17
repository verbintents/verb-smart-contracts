#!/usr/bin/env bash
set -u

RPC="https://sepolia-rollup.arbitrum.io/rpc"
EXPECTED_CHAIN="421614"

EXECUTOR="0x97139dc6D2ba5fb12C0DBC7026c1B15844BDfA03"
ADAPTER="0x350f7c63fD066a71343F05eacA809048a4d0B8aa"
AUTHORITY="0xc8BCa52E6ef91B0B3BDE381cA507dC06a13Ef442"

EIP712_TX="0xebeab75925693bf13f98b07169b54ca88b19d34c5ac0b9511f741f98eaf6acde"

PASS=0
FAIL=0

check() {
    if [[ "$2" == "true" ]]; then
        echo "[PASS] $1"
        ((PASS+=1))
    else
        echo "[FAIL] $1"
        ((FAIL+=1))
    fi
}

echo
echo "=========================================="
echo "       VERB LIVE TESTNET DEMO"
echo "       Arbitrum Sepolia"
echo "=========================================="

if ! command -v cast >/dev/null 2>&1; then
    echo "[ERROR] Foundry cast is not installed."
    exit 1
fi

CHAIN=$(cast chain-id --rpc-url "$RPC" 2>/dev/null || echo "ERROR")
check "Arbitrum Sepolia network" "$([[ "$CHAIN" == "$EXPECTED_CHAIN" ]] && echo true || echo false)"

EXECUTOR_CODE=$(cast code "$EXECUTOR" --rpc-url "$RPC" 2>/dev/null || echo "0x")
ADAPTER_CODE=$(cast code "$ADAPTER" --rpc-url "$RPC" 2>/dev/null || echo "0x")

check "VerbExecutor deployed" "$([[ "$EXECUTOR_CODE" != "0x" ]] && echo true || echo false)"
check "DelegatedAdapter deployed" "$([[ "$ADAPTER_CODE" != "0x" ]] && echo true || echo false)"

DELEGATION_CODE=$(cast code "$AUTHORITY" --rpc-url "$RPC" 2>/dev/null || echo "0x")
EXPECTED_DELEGATION="0xef0100${ADAPTER:2}"

check "EIP-7702 delegation verified" "$([[ "${DELEGATION_CODE,,}" == "${EXPECTED_DELEGATION,,}" ]] && echo true || echo false)"

NONCE=$(cast call "$AUTHORITY" "currentNonce()" --rpc-url "$RPC" 2>/dev/null || echo "ERROR")
EXPECTED_NONCE="0x$(printf '%064x' 1)"

check "EIP-712 application nonce is 1" "$([[ "$NONCE" == "$EXPECTED_NONCE" ]] && echo true || echo false)"

RECEIPT=$(cast receipt "$EIP712_TX" --rpc-url "$RPC" 2>/dev/null || true)
STATUS=$(printf '%s\n' "$RECEIPT" | grep -i 'status' | head -1 || true)

check "EIP-712 execution transaction successful" "$(printf '%s' "$STATUS" | grep -qi 'success' && echo true || echo false)"

echo
echo "=========================================="
echo "             FINAL REPORT"
echo "=========================================="
echo "Passed: $PASS"
echo "Failed: $FAIL"
echo
echo "Executor:  $EXECUTOR"
echo "Adapter:   $ADAPTER"
echo "Authority: $AUTHORITY"
echo "Network:   Arbitrum Sepolia"
echo
echo "EIP-712 transaction: $EIP712_TX"
echo "Read-only verification. No transaction broadcast."

if [[ "$FAIL" -gt 0 ]]; then
    exit 1
fi
