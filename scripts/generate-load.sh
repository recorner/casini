#!/usr/bin/env bash
# =============================================================================
# generate-load.sh — Transaction Load Generator for Scale Testing
#
# Generates a configurable stream of transactions between test wallets to
# stress-test the Bitcoin testnet4 node, mempool, and payment pipeline.
#
# Usage: ./scripts/generate-load.sh [options]
#   --tps TARGET_TPS          Target transactions per second (default: 2)
#   --duration SECONDS        Test duration in seconds (default: 300 = 5 min)
#   --amount BTC              Amount per tx (default: 0.001)
#   --container NAME          Docker container name (default: casini-bitcoin-node)
#   --wallets W1,W2,...       Comma-separated wallet names (default: sender,receiver,merchant,customer)
#   --mine-interval SECS      Auto-mine a block every N seconds (default: 30)
#   --no-mine                 Disable auto-mining (rely on external miner)
# =============================================================================
set -euo pipefail

# --------------- Defaults ---------------
TARGET_TPS=2
DURATION=300
TX_AMOUNT="0.001"
CONTAINER="casini-bitcoin-node"
WALLET_LIST="sender,receiver,merchant,customer"
MINE_INTERVAL=30
AUTO_MINE=true

# --------------- Parse Args ---------------
while [[ $# -gt 0 ]]; do
  case $1 in
    --tps)        TARGET_TPS="$2"; shift 2;;
    --duration)   DURATION="$2"; shift 2;;
    --amount)     TX_AMOUNT="$2"; shift 2;;
    --container)  CONTAINER="$2"; shift 2;;
    --wallets)    WALLET_LIST="$2"; shift 2;;
    --mine-interval) MINE_INTERVAL="$2"; shift 2;;
    --no-mine)    AUTO_MINE=false; shift;;
    *) echo "Unknown option: $1"; exit 1;;
  esac
done

IFS=',' read -ra WALLETS <<< "$WALLET_LIST"
WALLET_COUNT=${#WALLETS[@]}

if [ "$WALLET_COUNT" -lt 2 ]; then
  echo "ERROR: Need at least 2 wallets for load generation."
  exit 1
fi

cli() {
  docker exec "$CONTAINER" bitcoin-cli -datadir=/home/bitcoin/.bitcoin "$@"
}

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }

# --------------- Pre-flight Checks ---------------
log "============================================"
log " Casini — Transaction Load Generator"
log "============================================"
log "  Target TPS:     ${TARGET_TPS}"
log "  Duration:        ${DURATION}s"
log "  TX amount:       ${TX_AMOUNT} BTC"
log "  Wallets:         ${WALLET_LIST}"
log "  Auto-mine:       ${AUTO_MINE} (every ${MINE_INTERVAL}s)"
log "============================================"

# Verify wallets exist and have balance
for w in "${WALLETS[@]}"; do
  BAL=$(cli -rpcwallet="$w" getbalance 2>/dev/null || echo "0")
  log "Wallet '${w}': ${BAL} BTC"
  HAS_FUNDS=$(awk "BEGIN { print ($BAL > 0) ? 1 : 0 }")
  if [ "$HAS_FUNDS" = "0" ]; then
    log "WARNING: Wallet '${w}' has no funds. Run setup-wallet.sh first."
  fi
done

# Pre-generate destination addresses for each wallet
declare -A DEST_ADDRS
for w in "${WALLETS[@]}"; do
  DEST_ADDRS[$w]=$(cli -rpcwallet="$w" getnewaddress "load-test" "bech32m")
done

# --------------- Metrics ---------------
TX_SENT=0
TX_FAILED=0
START_TIME=$(date +%s)
LAST_MINE_TIME=$START_TIME

# Mining address for auto-mine
MINE_ADDR=""
if $AUTO_MINE; then
  MINE_ADDR=$(cli -rpcwallet="mining" getnewaddress "load-mine" "bech32m" 2>/dev/null || echo "")
  if [ -z "$MINE_ADDR" ]; then
    log "WARNING: Could not get mining address. Auto-mining disabled."
    AUTO_MINE=false
  fi
fi

# Compute sleep between transactions
SLEEP_INTERVAL=$(awk "BEGIN { printf \"%.4f\", 1.0 / ${TARGET_TPS} }")

# --------------- Load Generation Loop ---------------
log "Starting load generation..."

WALLET_IDX=0
while true; do
  NOW=$(date +%s)
  ELAPSED=$((NOW - START_TIME))

  if [ "$ELAPSED" -ge "$DURATION" ]; then
    break
  fi

  # Round-robin: pick sender and receiver
  SENDER="${WALLETS[$WALLET_IDX]}"
  RECEIVER_IDX=$(( (WALLET_IDX + 1) % WALLET_COUNT ))
  RECEIVER="${WALLETS[$RECEIVER_IDX]}"
  WALLET_IDX=$(( (WALLET_IDX + 1) % WALLET_COUNT ))

  DEST="${DEST_ADDRS[$RECEIVER]}"

  # Send transaction
  TXID=$(cli -rpcwallet="$SENDER" sendtoaddress "$DEST" "$TX_AMOUNT" "" "" true 2>&1) || true

  if echo "$TXID" | grep -q "^[a-f0-9]\{64\}$"; then
    TX_SENT=$((TX_SENT + 1))
  else
    TX_FAILED=$((TX_FAILED + 1))
    # If fee-related failure, try with higher fee
    if echo "$TXID" | grep -qi "fee\|insufficient"; then
      log "TX failed (${SENDER}->${RECEIVER}): ${TXID}"
    fi
  fi

  # Auto-mine periodically
  if $AUTO_MINE; then
    SINCE_MINE=$((NOW - LAST_MINE_TIME))
    if [ "$SINCE_MINE" -ge "$MINE_INTERVAL" ]; then
      BLOCK=$(cli -rpcwallet="mining" generatetoaddress 1 "$MINE_ADDR" 10000000 2>/dev/null | jq -r '.[0]' 2>/dev/null || echo "failed")
      if [ "$BLOCK" != "failed" ] && [ "$BLOCK" != "null" ]; then
        MEMPOOL=$(cli getmempoolinfo 2>/dev/null | jq -r '.size' 2>/dev/null || echo "?")
        log "Auto-mined block. Mempool: ${MEMPOOL} txs | Sent: ${TX_SENT} | Failed: ${TX_FAILED} | Elapsed: ${ELAPSED}s"
      fi
      LAST_MINE_TIME=$(date +%s)
    fi
  fi

  # Progress report every 50 txs
  if [ $((TX_SENT % 50)) -eq 0 ] && [ "$TX_SENT" -gt 0 ]; then
    ACTUAL_TPS=$(awk "BEGIN { printf \"%.2f\", ${TX_SENT} / ($ELAPSED + 1) }")
    MEMPOOL_SIZE=$(cli getmempoolinfo 2>/dev/null | jq -r '.size' 2>/dev/null || echo "?")
    log "Progress: ${TX_SENT} sent, ${TX_FAILED} failed, ${ACTUAL_TPS} actual TPS, mempool: ${MEMPOOL_SIZE}"
  fi

  sleep "$SLEEP_INTERVAL"
done

# --------------- Final Report ---------------
END_TIME=$(date +%s)
TOTAL_TIME=$((END_TIME - START_TIME))
ACTUAL_TPS=$(awk "BEGIN { printf \"%.2f\", ${TX_SENT} / ($TOTAL_TIME + 1) }")
MEMPOOL_FINAL=$(cli getmempoolinfo 2>/dev/null | jq -r '.size' 2>/dev/null || echo "?")
HEIGHT=$(cli getblockcount 2>/dev/null || echo "?")

log ""
log "============================================"
log " Load Test Complete"
log "============================================"
log "  Duration:           ${TOTAL_TIME}s"
log "  Transactions sent:  ${TX_SENT}"
log "  Transactions failed: ${TX_FAILED}"
log "  Actual TPS:         ${ACTUAL_TPS}"
log "  Final mempool size: ${MEMPOOL_FINAL}"
log "  Final block height: ${HEIGHT}"
log "============================================"
