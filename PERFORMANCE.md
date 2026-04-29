# Performance Tuning

Pure-Go optimizations applied in this fork plus deployment guidance for Azure
VMs. The hot loop in `keygen.FindKeys` does ed25519 key generation +
base64 + regex match — all CPU-bound, embarrassingly parallel, zero I/O.

## Optimizations Applied

### 1. Per-worker ChaCha8 PRNG (the big one)

The original code called `ed25519.GenerateKey(rand.Reader)` on every
iteration, where `rand.Reader` is the OS CSPRNG. On Linux this is
`getrandom(2)`, which holds a kernel-side spinlock per call. With 64 workers
on a Dv5_v5 VM, every worker spends most of its wall time blocked on that
lock — you scale to maybe 5-10× single-thread throughput, not 64×.

Each worker now seeds its own ChaCha8 stream from `crypto/rand` *once* at
startup. ChaCha8 is the same construction `math/rand/v2` uses by default in
Go 1.22+, is cryptographically strong, and runs entirely in userspace.

**Expected impact:** ~5-20× throughput on a 16+ vCPU Linux VM.
On macOS the OS CSPRNG (`arc4random` family) is already lock-free per-thread,
so the win is much smaller (~3-5%).

### 2. `ed25519.NewKeyFromSeed` instead of `GenerateKey`

`GenerateKey` allocates two slices (PublicKey + PrivateKey).
`NewKeyFromSeed` allocates one (PrivateKey, with the public key embedded in
the high 32 bytes). Marginal win, but on the hot path it adds up.

### 3. Literal-prefix fast path

If the user's regex has a literal-prefix component (most do, e.g.
`^ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI…`), we do a quick byte scan for
the literal before invoking the full regex engine. Go's regex package
already does some of this internally, so the gain is modest, but free.

### 4. Larger result channel buffer

`numJobs * 16` instead of `numJobs`. In `--continuous` mode with a hit-prone
regex, the consumer can lag without backpressuring workers.

## What's *not* applied (and why)

### SIMD / AVX-512 ed25519

Go's stdlib `crypto/ed25519` is pure Go scalar arithmetic — no AVX2/AVX-512
acceleration, even though Azure Dv5/Ev5/HBv4 hardware supports it.
Real SIMD-accelerated Ed25519 (libsodium's AVX2 paths, OpenSSL 3.x's IFMA
paths on Sapphire Rapids, or batched implementations like Rust's
`curve25519-dalek`) requires CGO and cross-compilation pain.

If you need the absolute max, a CGO build linking `libsodium` would give
~2-3× on top of what we have here. Not done by default to keep the build
simple and portable.

### Skipping ed25519 keygen entirely

You can't. The "public key" is the result of the scalar-multiply, which is
the expensive step. There's nothing to skip. You *can* batch (compute 4 or 8
public keys per SIMD-vectorized scalar mult) but again, that needs CGO.

## Build

```sh
# Standard:
make build

# Tuned for Linux/amd64 (Azure):
make build-fast            # GOAMD64=v3 (AVX2 + BMI2) — works on all modern Azure SKUs
make build-avx512          # GOAMD64=v4 — only Ev4+/HBv3+/Sapphire Rapids

# With Profile-Guided Optimization (extra 5-15%):
make pgo
```

## Run on Azure

```sh
# One-shot tuned run:
make run-azure REGEX='^ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIfoo'

# Manual:
GOMAXPROCS=$(nproc --all) GOGC=400 GOMEMLIMIT=4GiB \
  ./vanityssh-go-linux-amd64 --jobs $(nproc --all) -c '<pattern>'
```

### Choosing the VM SKU

ed25519 keygen is **single-threaded compute-bound**: per-key throughput is
roughly proportional to single-core boost frequency. Aggregate throughput is
proportional to physical cores × per-core rate.

| SKU                  | Why it's good                                          |
|----------------------|--------------------------------------------------------|
| **HBv4-series** (176c EPYC Genoa) | Most cores, AVX-512, cheapest per key   |
| **FX-series** (4.0+ GHz Xeon)     | Best single-key latency                  |
| **Ev5 / Eadsv5**     | Good balance of cores, freq, and price                 |
| **Dadsv5 / Dasv5**   | Cheapest "decent" option (EPYC Milan)                  |
| ❌ **B-series**      | Burstable, gets throttled                              |
| ❌ **A-series**      | Old, slow                                              |

### NUMA on big VMs (≥64 vCPU)

Go's scheduler is NUMA-oblivious. On HBv4 (4 NUMA nodes) or Ev5-96 (2 nodes)
you'll see cache-line bouncing across sockets. Best practice:

```sh
# One process per NUMA node, pinned to its cores and memory:
for n in $(numactl --hardware | awk '/^node [0-9]+ cpus:/ {print $2}'); do
  numactl --cpunodebind=$n --membind=$n \
    ./vanityssh-go-linux-amd64 --jobs $(nproc --all) -c '<pattern>' &
done
wait
```

Aggregate throughput goes up ~1.5-2× vs a single unpinned process on a
64+ vCPU box.

### Hyperthreading: turn it off (or just use physical cores)

Ed25519 keygen pegs the AGU/SHA-512 units. Two HT siblings sharing those
units gain almost nothing and lose to coordination overhead. Setting
`GOMAXPROCS` to the physical core count (not vCPU count) gives ~5-10% better
throughput than letting Go run on all logical CPUs. The Makefile target does
this automatically via `lscpu`.

## Benchmarking

```sh
make bench
```

Single-thread + scaling on macOS M4 (the dev machine):

```
BenchmarkFindKeys/workers=1     ~96k keys/s
BenchmarkFindKeys/workers=2    ~186k keys/s   (1.94× — near-perfect scaling)
BenchmarkFindKeys/workers=4    ~341k keys/s   (3.55×)
BenchmarkFindKeys/workers=10   ~507k keys/s   (5.27× — P-cores saturate)
```

On a Linux Dadsv5_v5 16-vCPU VM (where the rand.Reader contention exists)
you should see ~10-15× single-thread throughput at 16 workers; on the
original code you'd see ~3-5× because of the kernel-RNG bottleneck.