#!/usr/bin/env bash
# =============================================================================
# Casini — Testnet4 Solo CPU Mining Script
#
# Uses bitcoin-cli generatetoaddress to mine blocks directly.
# Testnet4's 20-minute difficulty exception makes CPU mining viable:
# after 20 min with no block, difficulty drops to 1.
#
# Environment variables (set in docker-compose.yml):
#   BITCOIN_RPC_HOST      — Node hostname (default: bitcoin-node)
#   BITCOIN_RPC_PORT      — RPC port (default: 48332)
#   BITCOIN_RPC_USER      — RPC username
#   BITCOIN_RPC_PASSWORD  — RPC password
#   MINING_TARGET_BTC     — Target balance in BTC (default: 500)
#   MINING_WALLET         — Wallet name (default: mining)
#   BLOCKS_PER_BATCH      — Blocks to mine per generatetoaddress call (default: 1)
# =============================================================================
set -euo pipefail

# --------------- Configuration ---------------
RPC_HOST="${BITCOIN_RPC_HOST:-bitcoin-node}"
RPC_PORT="${BITCOIN_RPC_PORT:-48332}"
RPC_USER="${BITCOIN_RPC_USER:?BITCOIN_RPC_USER must be set}"
RPC_PASS="${BITCOIN_RPC_PASSWORD:?BITCOIN_RPC_PASSWORD must be set}"
TARGET_BTC="${MINING_TARGET_BTC:-500}"
WALLET="${MINING_WALLET:-mining}"
BATCH="${BLOCKS_PER_BATCH:-1}"

# Build CLI command as an array to avoid word-splitting issues
CLI_ARGS=(-rpcconnect="${RPC_HOST}" -rpcport="${RPC_PORT}" -rpcuser="${RPC_USER}" -rpcpassword="${RPC_PASS}")

# --------------- Helpers ---------------
log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >&2; }

rpc() {
  bitcoin-cli "${CLI_ARGS[@]}" "$@" 2>/dev/null
}

rpc_wallet() {
  bitcoin-cli "${CLI_ARGS[@]}" -rpcwallet="${WALLET}" "$@" 2>/dev/null
}

wait_for_node() {
  log "Waiting for bitcoin node RPC to become available..."
  local attempt=0
  while ! rpc getblockchaininfo >/dev/null 2>&1; do
    attempt=$((attempt + 1))
    if [ $attempt -ge 120 ]; then
      log "ERROR: Node did not become available after 120 attempts. Exiting."
      exit 1
    fi
    sleep 5
  done
  log "Node RPC is available."
}

wait_for_ibd() {
  log "Checking initial block download status..."
  while true; do
    local ibd
    ibd=$(rpc getblockchaininfo | jq -r '.initialblockdownload')
    if [ "$ibd" = "false" ]; then
      log "Initial block download complete."
      break
    fi
    local progress
    progress=$(rpc getblockchaininfo | jq -r '.verificationprogress')
    log "IBD in progress... verification: $(echo "$progress * 100" | bc -l 2>/dev/null || echo "$progress")%"
    sleep 30
  done
}

setup_wallet() {
  log "Setting up mining wallet '${WALLET}'..."

  # Check if wallet already exists and is loaded
  local loaded
  loaded=$(rpc listwallets | jq -r ".[]" 2>/dev/null || echo "")
  if echo "$loaded" | grep -qx "${WALLET}"; then
    log "Wallet '${WALLET}' already loaded."
    return 0
  fi

  # Try loading existing wallet
  if rpc loadwallet "${WALLET}" >/dev/null 2>&1; then
    log "Loaded existing wallet '${WALLET}'."
    return 0
  fi

  # Create new wallet
  if rpc createwallet "${WALLET}" >/dev/null 2>&1; then
    log "Created new wallet '${WALLET}'."
    return 0
  fi

  log "ERROR: Could not create or load wallet '${WALLET}'."
  exit 1
}

get_mining_address() {
  local addr
  # Try to reuse an existing address labeled 'mining'
  addr=$(rpc_wallet listlabels | jq -r '.[]' 2>/dev/null | head -1)
  if [ -n "$addr" ]; then
    addr=$(rpc_wallet getaddressesbylabel "mining" 2>/dev/null | jq -r 'keys[0]' 2>/dev/null || echo "")
  fi

  if [ -z "$addr" ] || [ "$addr" = "null" ]; then
    addr=$(rpc_wallet getnewaddress "mining" "bech32m")
    log "Generated new mining address: ${addr}"
  else
    log "Reusing mining address: ${addr}"
  fi
  echo "$addr"
}

get_balance() {
  rpc_wallet getbalance 2>/dev/null || echo "0"
}

get_immature_balance() {
  rpc_wallet getbalances 2>/dev/null | jq -r '.mine.immature // 0'
}

get_block_height() {
  rpc getblockcount 2>/dev/null || echo "0"
}

# --------------- Main Mining Loop ---------------
main() {
  log "============================================"
  log " Casini — Testnet4 CPU Miner"
  log " Target: ${TARGET_BTC} BTC"
  log "============================================"

  wait_for_node
  wait_for_ibd
  setup_wallet

  MINING_ADDR=$(get_mining_address)
  log "Mining to address: ${MINING_ADDR}"

  local blocks_mined=0
  local start_time
  start_time=$(date +%s)
  local mined_hashes=""  # track hashes of blocks we mined

  while true; do
    local balance
    balance=$(get_balance)
    local immature
    immature=$(get_immature_balance)
    local height
    height=$(get_block_height)

    log "--- Status ---"
    log "  Block height:      ${height}"
    log "  Blocks mined:      ${blocks_mined}"
    log "  Spendable balance: ${balance} BTC"
    log "  Immature balance:  ${immature} BTC"
    log "  Target:            ${TARGET_BTC} BTC"

    # Check for orphaned blocks
    if [ -n "$mined_hashes" ]; then
      local orphaned=0
      for bh in $mined_hashes; do
        local conf
        conf=$(rpc getblock "$bh" 2>/dev/null | jq -r '.confirmations // -1' 2>/dev/null || echo "-1")
        if [ "$conf" = "-1" ]; then
          log "  WARNING: Block $bh was ORPHANED!"
          orphaned=$((orphaned + 1))
        fi
      done
      if [ "$orphaned" -gt 0 ]; then
        log "  WARNING: ${orphaned} block(s) orphaned! Rewards lost."
      fi
    fi

    # Check if spendable balance meets target
    local reached
    reached=$(echo "${balance} >= ${TARGET_BTC}" | bc -l 2>/dev/null || echo "0")
    if [ "$reached" = "1" ]; then
      local elapsed=$(( $(date +%s) - start_time ))
      log "============================================"
      log " TARGET REACHED: ${balance} BTC (>= ${TARGET_BTC} BTC)"
      log " Total blocks mined: ${blocks_mined}"
      log " Elapsed time: $((elapsed / 3600))h $(( (elapsed % 3600) / 60 ))m $((elapsed % 60))s"
      log "============================================"
      log "Continuing to mine to confirm transactions and mature coinbases..."
    fi

    log "Mining ${BATCH} block(s)..."

    # Check if prev block timestamp is ahead of real time.
    # If so, generatetoaddress can't trigger the 20-min rule — skip straight
    # to cpu_miner to avoid wasting ~10s on a guaranteed failure.
    local prev_hash prev_time now_ts use_cpu=0
    prev_hash=$(rpc getbestblockhash) || true
    if [ -n "$prev_hash" ]; then
      prev_time=$(rpc getblockheader "$prev_hash" | jq -r '.time') || true
      now_ts=$(date +%s)
      if [ -n "$prev_time" ] && [ "$prev_time" -gt "$now_ts" ]; then
        use_cpu=1
      fi
    fi

    if [ "$use_cpu" = "0" ]; then
      local result
      result=$(rpc_wallet generatetoaddress "${BATCH}" "${MINING_ADDR}" 10000000 2>&1) || true

      if echo "$result" | jq -e '.[0]' >/dev/null 2>&1; then
        local new_blocks
        new_blocks=$(echo "$result" | jq 'length')
        blocks_mined=$((blocks_mined + new_blocks))
        local block_hash
        block_hash=$(echo "$result" | jq -r '.[0]')
        log "Mined ${new_blocks} block(s) via generatetoaddress. Latest: ${block_hash}"
      else
        use_cpu=1
      fi
    fi

    if [ "$use_cpu" = "1" ]; then
      # Use cpu_miner.py which sets timestamp to prev_time+1200 to trigger
      # the BIP-94 20-minute difficulty exception at difficulty 1.
      local miner_output="/tmp/miner_output.$$"
      python3 /opt/cpu_miner.py \
        --rpchost "${RPC_HOST}" \
        --rpcport "${RPC_PORT}" \
        --rpcuser "${RPC_USER}" \
        --rpcpassword "${RPC_PASS}" \
        --address "${MINING_ADDR}" \
        --blocks "${BATCH}" 2>&1 | tee "$miner_output" | while IFS= read -r line; do log "  $line"; done || true

      local miner_result
      miner_result=$(cat "$miner_output" 2>/dev/null || echo "")
      rm -f "$miner_output"

      if echo "$miner_result" | grep -q "Block ACCEPTED"; then
        local new_blocks
        new_blocks=$(echo "$miner_result" | grep -c "Block ACCEPTED")
        blocks_mined=$((blocks_mined + new_blocks))
        # Extract accepted block hashes for orphan tracking
        local accepted_hashes
        accepted_hashes=$(echo "$miner_result" | grep "Block ACCEPTED" | grep -oP 'Hash: \K[0-9a-f]+')
        for bh in $accepted_hashes; do
          mined_hashes="${mined_hashes} ${bh}"
        done
        log "Mined ${new_blocks} block(s) via cpu_miner."
      else
        log "cpu_miner did not produce a block. Retrying..."
        sleep 2
        continue
      fi
    fi

    # Brief pause between batches
    sleep 2
  done
}

main "$@"
