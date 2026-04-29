#!/usr/bin/env bash
# run-numa.sh — Launch one vanityssh process per NUMA node on big Azure VMs,
# each pinned to its node's CPUs and memory. On HB120rs_v3 (4 nodes × 30 cores)
# this typically gains 5-10% throughput vs a single 120-worker process by
# eliminating cross-socket cache-line bouncing on the shared atomic counters
# and Go scheduler queues.
#
# Usage:
#   ./scripts/run-numa.sh '<regex>' [extra-vanityssh-args...]
#
# Example:
#   ./scripts/run-numa.sh 'vyos.*vyos' -c
#   ./scripts/run-numa.sh '^ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI[A-Z]{6}' -c
#
# Output: each process writes to out/node<N>.log; aggregate progress is
# printed to stdout once per second. Ctrl+C kills all child processes.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="$REPO_ROOT/vanityssh-go-linux-amd64"

# --- argument parsing -------------------------------------------------------

if [[ $# -lt 1 ]]; then
    cat >&2 <<EOF
usage: $(basename "$0") '<regex>' [extra-args...]

Required: regex pattern.
Optional: extra args passed through to each vanityssh process (e.g. -c, -p).

Run from the repo root or any directory; resolves the binary at:
  $BIN
EOF
    exit 1
fi

REGEX="$1"; shift
EXTRA_ARGS=("$@")

[[ -x "$BIN" ]] || {
    echo "error: binary not found or not executable: $BIN" >&2
    echo "build it first with:  make build-fast    (or: ./scripts/azure-bootstrap.sh)" >&2
    exit 2
}

command -v numactl >/dev/null || {
    echo "error: numactl not installed. install with:" >&2
    echo "  apt install numactl   (Debian/Ubuntu)" >&2
    echo "  dnf install numactl   (RHEL/Rocky/Alma)" >&2
    exit 3
}

# --- discover NUMA topology -------------------------------------------------

mapfile -t NODES < <(numactl --hardware | awk '/^node [0-9]+ cpus:/ {print $2}')
NUM_NODES=${#NODES[@]}

if [[ $NUM_NODES -eq 0 ]]; then
    echo "error: could not parse NUMA topology from numactl --hardware" >&2
    exit 4
fi

# Cores per node (count the CPU list for node 0, assume balanced).
CORES_PER_NODE=$(numactl --hardware | awk '/^node 0 cpus:/ {print NF-3}')
[[ $CORES_PER_NODE -gt 0 ]] || CORES_PER_NODE=$(($(nproc) / NUM_NODES))

echo "NUMA topology: $NUM_NODES nodes × $CORES_PER_NODE cores each"

# --- launch one process per node --------------------------------------------

OUTDIR="$REPO_ROOT/out"
mkdir -p "$OUTDIR"
rm -f "$OUTDIR"/node*.log

PIDS=()

cleanup() {
    echo
    echo "stopping $NUM_NODES processes..."
    for pid in "${PIDS[@]}"; do
        kill -INT "$pid" 2>/dev/null || true
    done
    wait 2>/dev/null || true
    echo "all processes stopped. logs preserved in $OUTDIR/"
    exit 0
}
trap cleanup INT TERM

for node in "${NODES[@]}"; do
    LOG="$OUTDIR/node${node}.log"
    numactl --cpunodebind="$node" --membind="$node" -- \
        env GOMAXPROCS="$CORES_PER_NODE" GOGC=400 GOMEMLIMIT=4GiB \
        "$BIN" -j "$CORES_PER_NODE" "${EXTRA_ARGS[@]}" "$REGEX" \
        > "$LOG" 2>&1 &
    PIDS+=($!)
    echo "  node $node: PID ${PIDS[-1]}, $CORES_PER_NODE workers, log: $LOG"
done

# --- aggregate live status --------------------------------------------------

echo
echo "running. Press Ctrl+C to stop all processes."
echo "individual logs in: $OUTDIR/node*.log"
echo

# Print a header + per-second aggregate snapshot. The vanityssh status line
# uses CR (no newline) and the format:
#   " Keys: 1,234,567 | Rate: 470,123/s | Matches: 0 | Elapsed: 5s | ..."
# We grep the last status line per node, sum the rates, and print a single
# aggregated line per second.
START=$SECONDS
while :; do
    sleep 1
    sum_keys=0
    sum_rate=0
    sum_matches=0
    for node in "${NODES[@]}"; do
        LOG="$OUTDIR/node${node}.log"
        [[ -f "$LOG" ]] || continue
        line=$(tr -d '\r' < "$LOG" | tail -c 1024 | grep -o 'Keys: [0-9,]* | Rate: [0-9,]*/s | Matches: [0-9]*' | tail -1 || true)
        [[ -z "$line" ]] && continue
        keys=$(echo "$line" | sed -n 's/.*Keys: \([0-9,]*\).*/\1/p' | tr -d ',')
        rate=$(echo "$line" | sed -n 's/.*Rate: \([0-9,]*\).*/\1/p' | tr -d ',')
        matches=$(echo "$line" | sed -n 's/.*Matches: \([0-9]*\).*/\1/p')
        sum_keys=$((sum_keys + ${keys:-0}))
        sum_rate=$((sum_rate + ${rate:-0}))
        sum_matches=$((sum_matches + ${matches:-0}))
    done
    elapsed=$((SECONDS - START))
    printf '\r  AGGREGATE: %d keys, %d/s, %d matches, elapsed %ds   ' \
        "$sum_keys" "$sum_rate" "$sum_matches" "$elapsed"

    # Bail out if all child processes died (e.g. a single-shot match without -c).
    alive=0
    for pid in "${PIDS[@]}"; do
        kill -0 "$pid" 2>/dev/null && alive=$((alive+1))
    done
    if [[ $alive -eq 0 ]]; then
        echo
        echo "all processes finished."
        echo "matches:"
        for node in "${NODES[@]}"; do
            grep -A 100 'BEGIN OPENSSH PRIVATE KEY' "$OUTDIR/node${node}.log" 2>/dev/null || true
        done
        exit 0
    fi
done