#!/usr/bin/env python3
"""
cpu_miner.py — Testnet4 CPU solo miner with BIP-94 20-minute rule support.

Chain mining strategy: instead of mining one block and waiting idle for the
timestamp window to open, we build a chain of blocks (each child using the
previous as parent) during the wait period.  When submission windows open,
blocks are submitted in sequence.  A longer chain resists reorgs from
competing miners.

Usage:
  cpu_miner.py --rpchost HOST --rpcport PORT --rpcuser USER --rpcpassword PASS --address ADDR [--blocks N]
"""

import argparse
import base64
import hashlib
import http.client
import json
import os
import struct
import subprocess
import sys
import time
from binascii import hexlify, unhexlify

# ─── RPC ────────────────────────────────────────────────────────────────────

def rpc_call(host, port, user, password, method, params=None):
    payload = json.dumps({
        "jsonrpc": "1.0",
        "id": "miner",
        "method": method,
        "params": params or [],
    })
    auth_header = "Basic " + base64.b64encode(f"{user}:{password}".encode()).decode()
    conn = http.client.HTTPConnection(host, port, timeout=300)
    conn.request("POST", "/", payload, {
        "Content-Type": "application/json",
        "Authorization": auth_header,
    })
    resp = conn.getresponse()
    data = json.loads(resp.read().decode())
    conn.close()
    if data.get("error"):
        raise RuntimeError(f"RPC error ({method}): {data['error']}")
    return data["result"]


# ─── Crypto helpers ─────────────────────────────────────────────────────────

def sha256d(data):
    return hashlib.sha256(hashlib.sha256(data).digest()).digest()


def merkle_root(hashes):
    if not hashes:
        return b'\x00' * 32
    level = list(hashes)
    while len(level) > 1:
        if len(level) % 2 != 0:
            level.append(level[-1])
        next_level = []
        for i in range(0, len(level), 2):
            next_level.append(sha256d(level[i] + level[i + 1]))
        level = next_level
    return level[0]


def compact_size(n):
    if n < 0xfd:
        return struct.pack('<B', n)
    elif n <= 0xffff:
        return b'\xfd' + struct.pack('<H', n)
    elif n <= 0xffffffff:
        return b'\xfe' + struct.pack('<I', n)
    else:
        return b'\xff' + struct.pack('<Q', n)


def int_to_script_num(n):
    if n == 0:
        return b'\x00'
    negative = n < 0
    if negative:
        n = -n
    result = bytearray()
    while n > 0:
        result.append(n & 0xff)
        n >>= 8
    if result[-1] & 0x80:
        result.append(0x80 if negative else 0x00)
    elif negative:
        result[-1] |= 0x80
    return bytes(result)


def nbits_to_target(nbits_hex):
    nbits = int(nbits_hex, 16)
    exponent = (nbits >> 24) & 0xff
    mantissa = nbits & 0x7fffff
    if exponent <= 3:
        mantissa >>= 8 * (3 - exponent)
        target_int = mantissa
    else:
        target_int = mantissa << (8 * (exponent - 3))
    return target_int.to_bytes(32, byteorder='big')


def target_to_hex_be(target_bytes):
    return hexlify(target_bytes).decode()


# ─── Block construction ─────────────────────────────────────────────────────

DIFFICULTY_1_NBITS = "1d00ffff"
BLOCK_SUBSIDY = 50 * 100_000_000  # satoshis


def build_coinbase_tx(height, coinbase_value, script_pubkey, witness_commitment, extra_nonce=0):
    """Build a segwit coinbase tx.  Returns (raw_tx_hex, txid_display_hex)."""
    prevout = b'\x00' * 32 + b'\xff\xff\xff\xff'

    height_bytes = int_to_script_num(height)
    height_push = bytes([len(height_bytes)]) + height_bytes
    extra_bytes = struct.pack('<Q', extra_nonce)
    extra_push = bytes([len(extra_bytes)]) + extra_bytes
    script_sig = height_push + extra_push
    script_sig_with_len = compact_size(len(script_sig)) + script_sig
    sequence = b'\xff\xff\xff\xff'

    out0_value = struct.pack('<q', coinbase_value)
    out0_script = unhexlify(script_pubkey)
    out0 = out0_value + compact_size(len(out0_script)) + out0_script

    out1_value = struct.pack('<q', 0)
    out1_script = unhexlify(witness_commitment)
    out1 = out1_value + compact_size(len(out1_script)) + out1_script

    ver = struct.pack('<I', 2)
    locktime = struct.pack('<I', 0)

    tx_no_witness = (
        ver + b'\x01' + prevout + script_sig_with_len + sequence
        + b'\x02' + out0 + out1 + locktime
    )
    txid = sha256d(tx_no_witness)[::-1]

    witness_item = b'\x00' * 32
    witness_stack = b'\x01' + bytes([len(witness_item)]) + witness_item
    tx_with_witness = (
        ver + b'\x00\x01'
        + b'\x01' + prevout + script_sig_with_len + sequence
        + b'\x02' + out0 + out1
        + witness_stack + locktime
    )
    return hexlify(tx_with_witness).decode(), hexlify(txid).decode()


def empty_witness_commitment():
    """Witness commitment for a coinbase-only block (no other txs)."""
    commitment_hash = sha256d(b'\x00' * 64)
    return "6a24aa21a9ed" + hexlify(commitment_hash).decode()


def build_block_header(version, prev_hash_hex, mk_root_bytes, block_time, nbits_hex):
    """Build an 80-byte block header with nonce = 0."""
    hdr = bytearray()
    hdr += struct.pack('<i', version)
    hdr += unhexlify(prev_hash_hex)[::-1]
    hdr += mk_root_bytes
    hdr += struct.pack('<I', block_time)
    hdr += struct.pack('<I', int(nbits_hex, 16))
    hdr += struct.pack('<I', 0)
    return bytes(hdr)


def finalize_block(header, nonce, coinbase_hex, tx_hexes):
    """Set nonce in header, compute hash, serialise full block."""
    hdr = bytearray(header)
    struct.pack_into('<I', hdr, 76, nonce)
    hdr = bytes(hdr)
    block_hash = hexlify(sha256d(hdr)[::-1]).decode()
    tx_count = 1 + len(tx_hexes)
    data = hexlify(hdr).decode()
    data += hexlify(compact_size(tx_count)).decode()
    data += coinbase_hex
    for tx in tx_hexes:
        data += tx
    return block_hash, data


# ─── Nonce grinding with stale-tip detection ─────────────────────────────

GRINDER_PATH = os.path.join(os.path.dirname(os.path.abspath(__file__)), "nonce_grinder")


def grind_nonce(header, target_hex, rpc, original_tip, original_height,
                chain_len, timeout=860, label=""):
    """
    Run the nonce grinder while checking for stale tips.
    Returns nonce (int) on success, None on failure/timeout/stale.
    """
    host, port, user, password = rpc
    header_hex = hexlify(header).decode()
    proc = subprocess.Popen(
        [GRINDER_PATH, header_hex, target_hex],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
    )

    deadline = time.time() + timeout
    while time.time() < deadline:
        retcode = proc.poll()
        if retcode is not None:
            break
        try:
            cur_tip = rpc_call(host, port, user, password, "getbestblockhash", [])
            if cur_tip != original_tip:
                cur_ht = rpc_call(host, port, user, password, "getblockcount", [])
                real_advance = cur_ht - original_height
                if real_advance >= chain_len:
                    print(f"  {label}Tip advanced +{real_advance} blocks "
                          f"(we have {chain_len}), aborting")
                    proc.kill(); proc.wait()
                    return None
        except Exception:
            pass
        time.sleep(5)
    else:
        print(f"  {label}Nonce grinder timed out")
        proc.kill(); proc.wait()
        return None

    if proc.returncode != 0:
        stderr = proc.stderr.read()
        print(f"  {label}Grinder failed: {stderr.strip()}")
        return None

    return int(proc.stdout.read().strip())


# ─── Chain mining ───────────────────────────────────────────────────────────

MAX_CHAIN = 2


def mine_chain(rpc, address, extra_nonce=0):
    """
    Mine a chain of blocks: block 0 from template (with txs) + child blocks
    (coinbase-only) built during the wait period.  Submit in sequence as each
    block's timestamp window opens.

    Returns a list of accepted block hashes (may be empty).
    """
    host, port, user, password = rpc
    target_be = nbits_to_target(DIFFICULTY_1_NBITS)
    target_hex = target_to_hex_be(target_be)

    # ── Get template for block 0 ──
    template = rpc_call(host, port, user, password, "getblocktemplate",
                        [{"rules": ["segwit"]}])

    height_0 = template["height"]
    original_tip = template["previousblockhash"]
    version = template["version"]
    coinbase_value = template["coinbasevalue"]
    min_time = template["mintime"]

    prev_header = rpc_call(host, port, user, password, "getblockheader",
                           [original_tip])
    prev_time = prev_header["time"]
    original_height = height_0 - 1

    block_time_0 = max(prev_time + 1201, min_time)
    first_submit_at = block_time_0 - 7200
    now = time.time()

    if now < first_submit_at:
        print(f"  Chain mode: first submit in {int(first_submit_at - now)}s "
              f"(height {height_0})")
    else:
        print(f"  Chain mode: can submit immediately (height {height_0})")

    # Miner's scriptPubKey
    addr_info = rpc_call(host, port, user, password, "validateaddress",
                         [address])
    script_pubkey = addr_info["scriptPubKey"]

    # Witness commitment from template (covers template txs)
    wit_commit = template.get("default_witness_commitment", "")
    if not wit_commit:
        wit_commit = empty_witness_commitment()

    # ── Build block 0 ──
    cb_hex_0, cb_txid_0 = build_coinbase_tx(
        height_0, coinbase_value, script_pubkey, wit_commit, extra_nonce)

    tx_ids = [unhexlify(cb_txid_0)[::-1]]
    tx_hexes_0 = []
    for tx in template.get("transactions", []):
        tx_ids.append(unhexlify(tx["txid"])[::-1])
        tx_hexes_0.append(tx["data"])
    mk = merkle_root(tx_ids)

    hdr_0 = build_block_header(version, original_tip, mk,
                                block_time_0, DIFFICULTY_1_NBITS)

    num_txs = len(tx_hexes_0) + 1
    print(f"  [0] Height {height_0}, {num_txs} txs, "
          f"{coinbase_value/1e8:.8f} BTC, ts={block_time_0}")

    # ── Grind block 0 ──
    nonce_0 = grind_nonce(hdr_0, target_hex, rpc, original_tip,
                          original_height, chain_len=1, label="[0] ")
    if nonce_0 is None:
        return []
    print(f"  [0] Found nonce: {nonce_0}")

    hash_0, data_0 = finalize_block(hdr_0, nonce_0, cb_hex_0, tx_hexes_0)

    chain = [{
        'hash': hash_0,
        'data': data_0,
        'block_time': block_time_0,
        'height': height_0,
    }]

    # ── Extend chain with child blocks while waiting ──
    while len(chain) < MAX_CHAIN:
        now = time.time()
        time_left = first_submit_at - now
        if time_left < 60:
            break

        parent = chain[-1]
        idx = len(chain)
        child_height = parent['height'] + 1
        child_time = parent['block_time'] + 1201
        child_wit = empty_witness_commitment()

        child_cb_hex, child_cb_txid = build_coinbase_tx(
            child_height, BLOCK_SUBSIDY, script_pubkey, child_wit,
            extra_nonce + idx * 1000)

        child_mk = unhexlify(child_cb_txid)[::-1]
        child_hdr = build_block_header(version, parent['hash'], child_mk,
                                        child_time, DIFFICULTY_1_NBITS)

        print(f"  [{idx}] Height {child_height}, 1 tx, "
              f"{BLOCK_SUBSIDY/1e8:.8f} BTC, ts={child_time}")

        grind_timeout = min(860, max(30, int(time_left) - 10))
        child_nonce = grind_nonce(
            child_hdr, target_hex, rpc, original_tip, original_height,
            chain_len=len(chain) + 1,
            timeout=grind_timeout, label=f"[{idx}] ")
        if child_nonce is None:
            break
        print(f"  [{idx}] Found nonce: {child_nonce}")

        child_hash, child_data = finalize_block(child_hdr, child_nonce,
                                                 child_cb_hex, [])
        chain.append({
            'hash': child_hash,
            'data': child_data,
            'block_time': child_time,
            'height': child_height,
        })

    print(f"  Chain ready: {len(chain)} block(s), "
          f"heights {chain[0]['height']}-{chain[-1]['height']}")

    # ── Submit blocks as their timestamp windows open ──
    accepted = []

    for i, blk in enumerate(chain):
        submit_at = blk['block_time'] - 7200
        now = time.time()

        if now < submit_at:
            wait_s = int(submit_at - now)
            print(f"  [{i}] Waiting {wait_s}s for ts window "
                  f"(height {blk['height']})...")

            while True:
                now = time.time()
                remaining = submit_at - now
                if remaining <= 0:
                    break
                if remaining <= 2.0:
                    time.sleep(remaining)
                    break

                try:
                    cur_tip = rpc_call(host, port, user, password,
                                       "getbestblockhash", [])
                    if i == 0 and cur_tip != original_tip:
                        cur_ht = rpc_call(host, port, user, password,
                                          "getblockcount", [])
                        real_adv = cur_ht - original_height
                        if real_adv >= len(chain):
                            print(f"  [{i}] Chain outpaced during wait "
                                  f"(+{real_adv} vs our {len(chain)})")
                            return accepted
                except Exception:
                    pass

                sleep_for = (5.0 if remaining > 60
                             else 1.0 if remaining > 10
                             else 0.5)
                time.sleep(min(sleep_for, remaining))

        print(f"  [{i}] Submitting {blk['hash'][:24]}... "
              f"(height {blk['height']})")
        try:
            result = rpc_call(host, port, user, password, "submitblock",
                              [blk['data']])
        except Exception as e:
            print(f"  [{i}] Submit error: {e}")
            break

        if result is None:
            print(f"  *** Block ACCEPTED! Hash: {blk['hash']} ***")
            accepted.append(blk['hash'])
        elif result == "inconclusive":
            try:
                cur_ht = rpc_call(host, port, user, password,
                                  "getblockcount", [])
                remaining_chain = len(chain) - i - 1
                if remaining_chain > 0:
                    print(f"  [{i}] Inconclusive but {remaining_chain} more "
                          f"block(s) in chain — continuing")
                    accepted.append(blk['hash'])
                else:
                    print(f"  [{i}] Inconclusive, no more blocks. "
                          f"Chain at height {cur_ht}.")
                    break
            except Exception:
                print(f"  [{i}] Inconclusive")
                break
        else:
            print(f"  [{i}] REJECTED: {result}")
            break

    return accepted


# ─── CLI ────────────────────────────────────────────────────────────────────

def main():
    parser = argparse.ArgumentParser(description="Testnet4 CPU solo miner")
    parser.add_argument("--rpchost",
                        default=os.environ.get("BITCOIN_RPC_HOST", "bitcoin-node"))
    parser.add_argument("--rpcport", type=int,
                        default=int(os.environ.get("BITCOIN_RPC_PORT", "48332")))
    parser.add_argument("--rpcuser",
                        default=os.environ.get("BITCOIN_RPC_USER", ""))
    parser.add_argument("--rpcpassword",
                        default=os.environ.get("BITCOIN_RPC_PASSWORD", ""))
    parser.add_argument("--address", required=True, help="Mining address")
    parser.add_argument("--blocks", type=int, default=1,
                        help="Target blocks to mine")
    args = parser.parse_args()

    if not args.rpcuser or not args.rpcpassword:
        print("Error: RPC credentials required", file=sys.stderr)
        sys.exit(1)

    rpc = (args.rpchost, args.rpcport, args.rpcuser, args.rpcpassword)
    total_mined = 0
    extra_nonce = int(time.time()) & 0xffffffff

    attempts = 0
    while total_mined < args.blocks and attempts < 20:
        attempts += 1
        print(f"\n=== Mining round {attempts} "
              f"(mined {total_mined}/{args.blocks}) ===")
        hashes = mine_chain(rpc, args.address,
                            extra_nonce + attempts * 10000)
        if hashes:
            total_mined += len(hashes)
            attempts = 0
        else:
            print(f"  Round {attempts} produced no blocks, retrying...")

    print(f"\nMined {total_mined}/{args.blocks} blocks")
    return 0 if total_mined >= args.blocks else 1


if __name__ == "__main__":
    sys.exit(main())
