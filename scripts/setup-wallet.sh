#!/usr/bin/env bash
# =============================================================================
# setup-wallet.sh — Create and fund test wallets for scale testing
#
# Creates wallets: sender, receiver, merchant, customer
# Funds each from the mining wallet with configurable amounts
#
# Usage: ./scripts/setup-wallet.sh [fund_amount_per_wallet]
#   fund_amount_per_wallet — BTC to send to each wallet (default: 50)
# =============================================================================
set -euo pipefail

CONTAINER="${1:-casini-bitcoin-node}"
FUND_AMOUNT="${2:-50}"
MINING_WALLET="mining"
TEST_WALLETS=("sender" "receiver" "merchant" "customer")
ADDRESSES_PER_WALLET=10

cli() {
  docker exec "$CONTAINER" bitcoin-cli -datadir=/home/bitcoin/.bitcoin "$@"
}

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }

# Check mining wallet balance
BALANCE=$(cli -rpcwallet="${MINING_WALLET}" getbalance 2>/dev/null || echo "0")
NEEDED=$(awk "BEGIN { printf \"%.0f\", ${FUND_AMOUNT} * ${#TEST_WALLETS[@]} }")
log "Mining wallet balance: ${BALANCE} BTC"
log "Need: ${NEEDED} BTC (${FUND_AMOUNT} BTC x ${#TEST_WALLETS[@]} wallets)"

SUFFICIENT=$(awk "BEGIN { print (${BALANCE} >= ${NEEDED}) ? 1 : 0 }")
if [ "$SUFFICIENT" = "0" ]; then
  log "ERROR: Insufficient funds. Mine more blocks before running this script."
  exit 1
fi

for WALLET in "${TEST_WALLETS[@]}"; do
  log "--- Setting up wallet: ${WALLET} ---"

  # Create or load wallet
  LOADED=$(cli listwallets 2>/dev/null | jq -r '.[]' | grep -x "$WALLET" || true)
  if [ -z "$LOADED" ]; then
    if ! cli loadwallet "$WALLET" >/dev/null 2>&1; then
      cli createwallet "$WALLET" >/dev/null 2>&1
      log "Created wallet '${WALLET}'"
    else
      log "Loaded wallet '${WALLET}'"
    fi
  else
    log "Wallet '${WALLET}' already loaded"
  fi

  # Generate multiple addresses for UTXO diversity
  ADDRS=()
  for i in $(seq 1 "$ADDRESSES_PER_WALLET"); do
    ADDR=$(cli -rpcwallet="$WALLET" getnewaddress "${WALLET}-${i}" "bech32m")
    ADDRS+=("$ADDR")
  done
  log "Generated ${ADDRESSES_PER_WALLET} addresses for '${WALLET}'"

  # Fund wallet: split amount across multiple addresses
  AMOUNT_EACH=$(awk "BEGIN { printf \"%.8f\", ${FUND_AMOUNT} / ${ADDRESSES_PER_WALLET} }")
  log "Funding ${ADDRESSES_PER_WALLET} addresses with ${AMOUNT_EACH} BTC each..."

  # Build sendmany JSON
  SENDMANY="{"
  for i in "${!ADDRS[@]}"; do
    if [ "$i" -gt 0 ]; then SENDMANY+=","; fi
    SENDMANY+="\"${ADDRS[$i]}\":${AMOUNT_EACH}"
  done
  SENDMANY+="}"

  TXID=$(cli -rpcwallet="${MINING_WALLET}" sendmany "" "$SENDMANY" 2>&1)
  if echo "$TXID" | grep -q "^[a-f0-9]\{64\}$"; then
    log "Funded '${WALLET}' — txid: ${TXID}"
  else
    log "WARNING: sendmany may have failed for '${WALLET}': ${TXID}"
  fi
done

log ""
log "All wallets set up and funded."
log "Run ./scripts/check-balance.sh to verify balances."
log "Note: Funds become available after 1 confirmation (mine another block)."
