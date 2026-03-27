#!/usr/bin/env bash
# =============================================================================
# check-balance.sh — Display wallet balances for all Casini wallets
# Usage: ./scripts/check-balance.sh
# =============================================================================
set -euo pipefail

CONTAINER="${1:-casini-bitcoin-node}"

cli() {
  docker exec "$CONTAINER" bitcoin-cli -datadir=/home/bitcoin/.bitcoin "$@"
}

echo "============================================"
echo " Casini — Testnet4 Wallet Balances"
echo " $(date '+%Y-%m-%d %H:%M:%S')"
echo "============================================"
echo ""

# Get blockchain info
INFO=$(cli getblockchaininfo 2>/dev/null)
HEIGHT=$(echo "$INFO" | jq -r '.blocks')
CHAIN=$(echo "$INFO" | jq -r '.chain')
echo "Chain: ${CHAIN} | Block height: ${HEIGHT}"
echo ""

# List all loaded wallets
WALLETS=$(cli listwallets 2>/dev/null | jq -r '.[]')

if [ -z "$WALLETS" ]; then
  echo "No wallets loaded."
  exit 0
fi

printf "%-15s %15s %15s %15s %10s\n" "WALLET" "SPENDABLE" "IMMATURE" "TOTAL" "UTXOS"
printf "%-15s %15s %15s %15s %10s\n" "-------" "---------" "--------" "-----" "-----"

for w in $WALLETS; do
  BALANCES=$(cli -rpcwallet="$w" getbalances 2>/dev/null)
  SPENDABLE=$(echo "$BALANCES" | jq -r '.mine.trusted // 0')
  IMMATURE=$(echo "$BALANCES" | jq -r '.mine.immature // 0')
  TOTAL=$(awk "BEGIN { printf \"%.8f\", $SPENDABLE + $IMMATURE }")
  UTXO_COUNT=$(cli -rpcwallet="$w" listunspent 2>/dev/null | jq 'length' 2>/dev/null || echo "?")
  printf "%-15s %15s %15s %15s %10s\n" "$w" "$SPENDABLE" "$IMMATURE" "$TOTAL" "$UTXO_COUNT"
done

echo ""
echo "============================================"
