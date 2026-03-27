#!/usr/bin/env python3
"""Generate rpcauth credentials for bitcoin.conf and .env in one shot."""

import hmac
import hashlib
import os
import base64
import sys

def main():
    username = sys.argv[1] if len(sys.argv) > 1 else "casini"
    salt = os.urandom(16).hex()
    password = base64.urlsafe_b64encode(os.urandom(24)).decode("ascii").rstrip("=")
    password_hmac = hmac.new(
        salt.encode(), password.encode(), hashlib.sha256
    ).hexdigest()

    rpcauth_line = f"rpcauth={username}:{salt}${password_hmac}"

    print("# --- Paste into bitcoin-node/bitcoin.conf (replace existing rpcauth line) ---")
    print(rpcauth_line)
    print()
    print("# --- Paste into .env ---")
    print(f"BITCOIN_RPC_USER={username}")
    print(f"BITCOIN_RPC_PASSWORD={password}")
    print()
    print("# Done. Never commit .env or share these values.")

if __name__ == "__main__":
    main()
