# =============================================================================
# Bitcoin Core v30.2 — Testnet4 Node
# Multi-stage build: compile from source, copy only runtime binaries
# =============================================================================

# --------------- Stage 1: Builder ---------------
FROM ubuntu:24.04 AS builder

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential \
    cmake \
    pkgconf \
    python3 \
    git \
    ca-certificates \
    libevent-dev \
    libboost-dev \
    libsqlite3-dev \
    libzmq3-dev \
  && rm -rf /var/lib/apt/lists/*

# Clone Bitcoin Core v30.2 (latest stable, cmake build, full testnet4 support)
WORKDIR /build
RUN git clone --branch v30.2 --depth 1 https://github.com/bitcoin/bitcoin.git

WORKDIR /build/bitcoin
RUN cmake -B build \
      -DBUILD_GUI=OFF \
      -DWITH_ZMQ=ON \
      -DENABLE_WALLET=ON \
      -DENABLE_IPC=OFF \
      -DCMAKE_BUILD_TYPE=Release \
  && cmake --build build -j"$(nproc)" \
  && cmake --install build --prefix /opt/bitcoin

# --------------- Stage 2: Runtime ---------------
FROM ubuntu:24.04 AS runtime

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
    libevent-2.1-7 \
    libevent-pthreads-2.1-7 \
    libevent-extra-2.1-7 \
    libsqlite3-0 \
    libzmq5 \
  && rm -rf /var/lib/apt/lists/*

# Copy compiled binaries
COPY --from=builder /opt/bitcoin/bin/bitcoind   /usr/local/bin/
COPY --from=builder /opt/bitcoin/bin/bitcoin-cli /usr/local/bin/
COPY --from=builder /opt/bitcoin/bin/bitcoin-tx  /usr/local/bin/

# Create bitcoin user and data directory
RUN groupadd -r bitcoin && useradd -r -g bitcoin -m bitcoin \
  && mkdir -p /home/bitcoin/.bitcoin \
  && chown -R bitcoin:bitcoin /home/bitcoin

# Copy configuration
COPY bitcoin.conf /home/bitcoin/.bitcoin/bitcoin.conf
RUN chown bitcoin:bitcoin /home/bitcoin/.bitcoin/bitcoin.conf

# Testnet4 ports: P2P=48333, RPC=48332, ZMQ block=28332, ZMQ tx=28333
EXPOSE 48333 48332 28332 28333

VOLUME ["/home/bitcoin/.bitcoin"]

USER bitcoin
WORKDIR /home/bitcoin

ENTRYPOINT ["bitcoind", "-datadir=/home/bitcoin/.bitcoin", "-printtoconsole"]
