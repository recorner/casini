# =============================================================================
# Bitcoin Testnet4 CPU Miner
# Includes:
#   - bitcoin-cli for generatetoaddress (works when real time > prev_time + 1200)
#   - cpu_miner.py + nonce_grinder for BIP-94 20-min rule exploitation
#     (sets future timestamp to trigger difficulty-1 exception)
#
# Requires: build bitcoin-node image first (docker compose build bitcoin-node)
# =============================================================================

FROM casini-bitcoin-node AS node-bins

# --- Build stage for nonce_grinder ---
FROM ubuntu:24.04 AS grinder-build

ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
    gcc \
    libc6-dev \
  && rm -rf /var/lib/apt/lists/*

COPY nonce_grinder.c /tmp/nonce_grinder.c
RUN gcc -O3 -march=native -o /tmp/nonce_grinder /tmp/nonce_grinder.c -lpthread

# --- Runtime ---
FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive
ENV PYTHONUNBUFFERED=1

RUN apt-get update && apt-get install -y --no-install-recommends \
    jq \
    bc \
    bash \
    python3 \
    libevent-core-2.1-7t64 \
    libevent-extra-2.1-7t64 \
  && rm -rf /var/lib/apt/lists/*

# Copy bitcoin-cli from the pre-built node image
COPY --from=node-bins /usr/local/bin/bitcoin-cli /usr/local/bin/bitcoin-cli

# Copy nonce grinder binary
COPY --from=grinder-build /tmp/nonce_grinder /opt/nonce_grinder
RUN chmod +x /opt/nonce_grinder

# Copy mining scripts
COPY cpu_miner.py /opt/cpu_miner.py
COPY mine.sh /opt/mine.sh
RUN chmod +x /opt/mine.sh /opt/cpu_miner.py

ENTRYPOINT ["/opt/mine.sh"]
