#!/usr/bin/env bash
# =============================================================================
# wait-for-sync.sh — Wait for Bitcoin Core testnet4 IBD to complete
# Usage: ./scripts/wait-for-sync.sh
# =============================================================================
set -euo pipefail

CONTAINER="${1:-casini-bitcoin-node}"

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }

cli() {
  docker exec "$CONTAINER" bitcoin-cli -datadir=/home/bitcoin/.bitcoin "$@"
}

log "Waiting for node to respond..."
until cli getblockchaininfo >/dev/null 2>&1; do
  sleep 5
done

log "Node is responding. Monitoring sync progress..."

while true; do
  INFO=$(cli getblockchaininfo 2>/dev/null)
  IBD=$(echo "$INFO" | jq -r '.initialblockdownload')
  HEADERS=$(echo "$INFO" | jq -r '.headers')
  BLOCKS=$(echo "$INFO" | jq -r '.blocks')
  PROGRESS=$(echo "$INFO" | jq -r '.verificationprogress')
  CHAIN=$(echo "$INFO" | jq -r '.chain')
  PCT=$(awk "BEGIN { printf \"%.2f\", $PROGRESS * 100 }")

  log "Chain: ${CHAIN} | Headers: ${HEADERS} | Blocks: ${BLOCKS} | Progress: ${PCT}% | IBD: ${IBD}"

  if [ "$IBD" = "false" ]; then
    log "Sync complete! Node is fully caught up."
    log "  Chain:   ${CHAIN}"
    log "  Height:  ${BLOCKS}"
    log "  Headers: ${HEADERS}"
    exit 0
  fi

  sleep 15
done
