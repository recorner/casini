/*
 * nonce_grinder.c — Multi-threaded SHA256d nonce scanner for Bitcoin mining
 *
 * Usage: nonce_grinder <header_hex> <target_hex> [threads]
 *
 * - header_hex: 80-byte block header as 160 hex characters (nonce at bytes 76-79)
 * - target_hex: 32-byte target as 64 hex characters (big-endian, as from nbits_to_target)
 * - threads:    number of threads (default: all available CPUs)
 *
 * The target is internally reversed to match SHA256 output byte order
 * (Bitcoin treats SHA256 output as a little-endian uint256).
 *
 * Outputs valid nonce as decimal on stdout, exits 0 on success, 1 if exhausted.
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <pthread.h>
#include <unistd.h>

/* -- Inline SHA-256 (no external dependency) ------------------------------ */

static const uint32_t K[64] = {
    0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
    0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
    0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
    0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
    0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
    0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
    0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
    0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2
};

#define RR(x,n) (((x)>>(n))|((x)<<(32-(n))))
#define CH(x,y,z) (((x)&(y))^((~(x))&(z)))
#define MAJ(x,y,z) (((x)&(y))^((x)&(z))^((y)&(z)))
#define EP0(x) (RR(x,2)^RR(x,13)^RR(x,22))
#define EP1(x) (RR(x,6)^RR(x,11)^RR(x,25))
#define SIG0(x) (RR(x,7)^RR(x,18)^((x)>>3))
#define SIG1(x) (RR(x,17)^RR(x,19)^((x)>>10))

static inline uint32_t be32(const unsigned char *p) {
    return ((uint32_t)p[0]<<24)|((uint32_t)p[1]<<16)|((uint32_t)p[2]<<8)|p[3];
}

static inline void put_be32(unsigned char *p, uint32_t v) {
    p[0]=(unsigned char)(v>>24); p[1]=(unsigned char)(v>>16);
    p[2]=(unsigned char)(v>>8);  p[3]=(unsigned char)v;
}

static void sha256_transform(uint32_t state[8], const unsigned char block[64]) {
    uint32_t w[64], a,b,c,d,e,f,g,h,t1,t2;
    int i;
    for (i = 0; i < 16; i++) w[i] = be32(block + 4*i);
    for (i = 16; i < 64; i++) w[i] = SIG1(w[i-2]) + w[i-7] + SIG0(w[i-15]) + w[i-16];
    a=state[0]; b=state[1]; c=state[2]; d=state[3];
    e=state[4]; f=state[5]; g=state[6]; h=state[7];
    for (i = 0; i < 64; i++) {
        t1 = h + EP1(e) + CH(e,f,g) + K[i] + w[i];
        t2 = EP0(a) + MAJ(a,b,c);
        h=g; g=f; f=e; e=d+t1; d=c; c=b; b=a; a=t1+t2;
    }
    state[0]+=a; state[1]+=b; state[2]+=c; state[3]+=d;
    state[4]+=e; state[5]+=f; state[6]+=g; state[7]+=h;
}

static void sha256(const unsigned char *data, size_t len, unsigned char hash[32]) {
    uint32_t state[8] = {
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
        0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
    };
    unsigned char block[64];
    size_t i, off = 0;
    while (off + 64 <= len) { sha256_transform(state, data + off); off += 64; }
    size_t rem = len - off;
    memcpy(block, data + off, rem);
    block[rem] = 0x80;
    if (rem >= 56) {
        memset(block + rem + 1, 0, 64 - rem - 1);
        sha256_transform(state, block);
        memset(block, 0, 56);
    } else {
        memset(block + rem + 1, 0, 56 - rem - 1);
    }
    uint64_t bits = (uint64_t)len * 8;
    for (i = 0; i < 8; i++) block[56 + i] = (unsigned char)(bits >> (56 - 8*i));
    sha256_transform(state, block);
    for (i = 0; i < 8; i++) put_be32(hash + 4*i, state[i]);
}

static void sha256d(const unsigned char *data, size_t len, unsigned char hash[32]) {
    sha256(data, len, hash);
    sha256(hash, 32, hash);
}

/* -- Midstate optimization ------------------------------------------------ */

typedef struct {
    uint32_t midstate[8];
    unsigned char tail[16];
} mining_state;

static void precompute_midstate(const unsigned char header[80], mining_state *ms) {
    uint32_t state[8] = {
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
        0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
    };
    sha256_transform(state, header);
    memcpy(ms->midstate, state, sizeof(state));
    memcpy(ms->tail, header + 64, 16);
}

static void hash_with_midstate(const mining_state *ms, uint32_t nonce, unsigned char hash[32]) {
    unsigned char block[64];
    memcpy(block, ms->tail, 16);
    block[12] = (unsigned char)(nonce & 0xff);
    block[13] = (unsigned char)((nonce >> 8) & 0xff);
    block[14] = (unsigned char)((nonce >> 16) & 0xff);
    block[15] = (unsigned char)((nonce >> 24) & 0xff);
    block[16] = 0x80;
    memset(block + 17, 0, 64 - 17 - 8);
    block[56] = 0; block[57] = 0; block[58] = 0; block[59] = 0;
    block[60] = 0; block[61] = 0; block[62] = 0x02; block[63] = 0x80;

    uint32_t state[8];
    memcpy(state, ms->midstate, sizeof(state));
    sha256_transform(state, block);

    unsigned char first_hash[32];
    for (int i = 0; i < 8; i++) put_be32(first_hash + 4*i, state[i]);

    sha256(first_hash, 32, hash);
}

/* -- Target comparison ---------------------------------------------------- */

static int hash_meets_target(const unsigned char *hash, const unsigned char *target) {
    for (int i = 31; i >= 0; i--) {
        if (hash[i] < target[i]) return 1;
        if (hash[i] > target[i]) return 0;
    }
    return 1;
}

/* -- Multi-threading ------------------------------------------------------ */

static volatile int found = 0;
static volatile uint32_t found_nonce = 0;

static int hex2bin(const char *hex, unsigned char *bin, int bin_len) {
    for (int i = 0; i < bin_len; i++) {
        unsigned int byte;
        if (sscanf(hex + 2 * i, "%2x", &byte) != 1)
            return -1;
        bin[i] = (unsigned char)byte;
    }
    return 0;
}

typedef struct {
    mining_state ms;
    unsigned char target[32];
    uint32_t start;
    uint32_t end;
    int thread_id;
} worker_args;

static void *worker(void *arg) {
    worker_args *w = (worker_args *)arg;
    unsigned char hash[32];
    uint32_t nonce = w->start;
    uint64_t count = 0;

    while (nonce < w->end && !found) {
        hash_with_midstate(&w->ms, nonce, hash);

        if (hash_meets_target(hash, w->target)) {
            found_nonce = nonce;
            found = 1;
            return NULL;
        }
        nonce++;
        count++;
        if (count % 10000000 == 0) {
            fprintf(stderr, "T%d: %lluM nonces\n",
                    w->thread_id, (unsigned long long)(count / 1000000));
        }
    }
    return NULL;
}

int main(int argc, char *argv[]) {
    if (argc < 3) {
        fprintf(stderr, "Usage: %s <header_hex_160> <target_hex_64_be> [threads]\n", argv[0]);
        return 2;
    }

    const char *header_hex = argv[1];
    const char *target_hex = argv[2];
    int num_threads = (int)sysconf(_SC_NPROCESSORS_ONLN);
    if (argc >= 4) {
        num_threads = atoi(argv[3]);
        if (num_threads < 1) num_threads = 1;
    }

    if (strlen(header_hex) != 160) {
        fprintf(stderr, "Error: header must be exactly 160 hex chars (80 bytes)\n");
        return 2;
    }
    if (strlen(target_hex) != 64) {
        fprintf(stderr, "Error: target must be exactly 64 hex chars (32 bytes)\n");
        return 2;
    }

    unsigned char header[80];
    unsigned char target[32];

    if (hex2bin(header_hex, header, 80) != 0) {
        fprintf(stderr, "Error: invalid header hex\n");
        return 2;
    }
    if (hex2bin(target_hex, target, 32) != 0) {
        fprintf(stderr, "Error: invalid target hex\n");
        return 2;
    }

    /* Reverse target from big-endian to match SHA256 output byte order */
    for (int i = 0; i < 16; i++) {
        unsigned char tmp = target[i];
        target[i] = target[31 - i];
        target[31 - i] = tmp;
    }

    mining_state ms;
    precompute_midstate(header, &ms);

    fprintf(stderr, "Grinding with %d threads, midstate optimization...\n", num_threads);

    uint64_t range = (uint64_t)UINT32_MAX + 1;
    uint64_t chunk = range / num_threads;

    pthread_t *threads = malloc(sizeof(pthread_t) * num_threads);
    worker_args *args = malloc(sizeof(worker_args) * num_threads);

    for (int i = 0; i < num_threads; i++) {
        memcpy(&args[i].ms, &ms, sizeof(ms));
        memcpy(args[i].target, target, 32);
        args[i].start = (uint32_t)(chunk * i);
        args[i].end = (i == num_threads - 1) ? UINT32_MAX : (uint32_t)(chunk * (i + 1));
        args[i].thread_id = i;
        pthread_create(&threads[i], NULL, worker, &args[i]);
    }

    for (int i = 0; i < num_threads; i++) {
        pthread_join(threads[i], NULL);
    }

    free(threads);
    free(args);

    if (found) {
        printf("%u\n", found_nonce);
        return 0;
    }

    fprintf(stderr, "Exhausted nonce range without finding valid hash\n");
    return 1;
}
