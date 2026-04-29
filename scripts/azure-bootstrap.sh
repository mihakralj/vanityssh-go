#!/usr/bin/env bash
# azure-bootstrap.sh — One-shot installer + builder for vanityssh-go on a fresh
# Azure Linux VM. Detects the package manager, installs Go (pinning the
# version required by go.mod), installs perf-helper utilities, picks the right
# GOAMD64 microarchitecture level for the CPU, and produces a tuned binary.
#
# Usage:
#   git clone https://github.com/danielewood/vanityssh-go.git
#   cd vanityssh-go
#   ./scripts/azure-bootstrap.sh
#   ./vanityssh-go-linux-amd64 'yourpattern'
#
# Tested on: Ubuntu 22.04/24.04, Debian 12, RHEL/Rocky/Alma 9, Azure Linux 3.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

# --- helpers ---------------------------------------------------------------

log()  { printf '\033[1;36m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m!!  %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31mERR %s\033[0m\n' "$*" >&2; exit 1; }

require_root_or_sudo() {
    if [[ $EUID -eq 0 ]]; then
        SUDO=""
    elif command -v sudo >/dev/null 2>&1; then
        SUDO="sudo"
    else
        die "need root or sudo to install packages"
    fi
}

# --- detect distro --------------------------------------------------------

if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
else
    die "cannot detect distro: /etc/os-release missing"
fi

PKG_MGR=""
case "${ID:-}${ID_LIKE:-}" in
    *debian*|*ubuntu*) PKG_MGR="apt" ;;
    *rhel*|*fedora*|*centos*|*rocky*|*almalinux*) PKG_MGR="dnf" ;;
    *mariner*|*azurelinux*) PKG_MGR="tdnf" ;;
    *suse*) PKG_MGR="zypper" ;;
    *) warn "unknown distro '${ID:-?}', will try apt then dnf" ;;
esac

if [[ -z "$PKG_MGR" ]]; then
    for c in apt dnf tdnf zypper; do
        if command -v "$c" >/dev/null 2>&1; then PKG_MGR="$c"; break; fi
    done
fi
[[ -n "$PKG_MGR" ]] || die "no supported package manager found"

require_root_or_sudo
log "distro: ${PRETTY_NAME:-unknown} (pkg manager: $PKG_MGR)"

# --- install base packages -------------------------------------------------

install_pkgs() {
    local pkgs=("$@")
    case "$PKG_MGR" in
        apt)
            $SUDO env DEBIAN_FRONTEND=noninteractive apt-get update -qq
            $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${pkgs[@]}"
            ;;
        dnf)    $SUDO dnf install -y -q "${pkgs[@]}" ;;
        tdnf)   $SUDO tdnf install -y "${pkgs[@]}" ;;
        zypper) $SUDO zypper -n install "${pkgs[@]}" ;;
    esac
}

log "installing base build tools and runtime helpers"
# `make`+`gcc` for cgo-free Go we don't strictly need a C toolchain, but having
# `make` is required and `numactl` + `util-linux` (lscpu, taskset) are highly
# recommended for the perf knobs in the Makefile.
COMMON_PKGS=(make ca-certificates curl tar gzip)
case "$PKG_MGR" in
    apt)
        install_pkgs "${COMMON_PKGS[@]}" util-linux numactl
        ;;
    dnf|tdnf)
        install_pkgs "${COMMON_PKGS[@]}" util-linux numactl
        ;;
    zypper)
        install_pkgs "${COMMON_PKGS[@]}" util-linux numactl
        ;;
esac

# --- ensure correct Go toolchain ------------------------------------------

# Pull the required Go version straight from go.mod so we never drift.
REQUIRED_GO="$(awk '/^go [0-9]+\.[0-9]+(\.[0-9]+)?/ {print $2; exit}' go.mod)"
[[ -n "$REQUIRED_GO" ]] || die "could not parse go directive from go.mod"

# go.mod often only has major.minor (e.g. "1.25"); the official tarball
# requires the full triplet. Resolve to the latest patch in that minor.
if [[ ! "$REQUIRED_GO" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    log "resolving latest Go ${REQUIRED_GO}.x patch release"
    LATEST_PATCH="$(curl -fsSL "https://go.dev/dl/?mode=json&include=all" \
        | grep -oE "\"version\": *\"go${REQUIRED_GO//./\\.}\\.[0-9]+\"" \
        | head -n1 | grep -oE 'go[0-9]+\.[0-9]+\.[0-9]+' | sed 's/^go//')"
    [[ -n "$LATEST_PATCH" ]] || die "could not resolve Go ${REQUIRED_GO}.x"
    REQUIRED_GO="$LATEST_PATCH"
fi
log "required Go: $REQUIRED_GO"

GO_BIN=""
if command -v go >/dev/null 2>&1; then
    HAVE="$(go env GOVERSION 2>/dev/null | sed 's/^go//')"
    log "found existing Go: $HAVE"
    # Compare major.minor — patch differences are fine.
    have_mm="${HAVE%.*}"; need_mm="${REQUIRED_GO%.*}"
    if [[ "$have_mm" == "$need_mm" ]]; then
        GO_BIN="$(command -v go)"
    else
        warn "system Go $HAVE doesn't match required $REQUIRED_GO; installing pinned version"
    fi
fi

if [[ -z "$GO_BIN" ]]; then
    GO_TARBALL="go${REQUIRED_GO}.linux-amd64.tar.gz"
    GO_URL="https://go.dev/dl/${GO_TARBALL}"
    GO_INSTALL_DIR="/usr/local"

    log "downloading $GO_URL"
    tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
    curl -fsSL -o "$tmp/$GO_TARBALL" "$GO_URL"

    log "installing to $GO_INSTALL_DIR/go"
    $SUDO rm -rf "$GO_INSTALL_DIR/go"
    $SUDO tar -C "$GO_INSTALL_DIR" -xzf "$tmp/$GO_TARBALL"

    GO_BIN="$GO_INSTALL_DIR/go/bin/go"
    export PATH="$GO_INSTALL_DIR/go/bin:$PATH"

    # Persist for future shells (only adds the line if it isn't already there).
    PROFILE_LINE='export PATH=/usr/local/go/bin:$PATH'
    for rc in "$HOME/.bashrc" "$HOME/.profile"; do
        if [[ -f "$rc" ]] && ! grep -qF "$PROFILE_LINE" "$rc"; then
            echo "$PROFILE_LINE" >> "$rc"
        fi
    done
fi

log "Go: $($GO_BIN version)"

# --- pick GOAMD64 level for this CPU --------------------------------------
#
# v3 = AVX2 + BMI1/2 + FMA  (Skylake/Zen 2+ — every "modern" Azure SKU)
# v4 = AVX-512              (Ice Lake / Sapphire Rapids / EPYC Genoa = HBv4, Ev5 v5)
# v2 = SSE4.2 + POPCNT      (very old VMs)
# v1 = baseline             (last-resort safety)
detect_amd64_level() {
    local f
    f="$(grep -m1 '^flags' /proc/cpuinfo || true)"
    if grep -qE 'avx512f' <<<"$f"; then echo v4; return; fi
    if grep -qE 'avx2' <<<"$f" && grep -qE 'bmi2' <<<"$f"; then echo v3; return; fi
    if grep -qE 'sse4_2' <<<"$f"; then echo v2; return; fi
    echo v1
}

GOAMD64_LEVEL="$(detect_amd64_level)"
log "selected GOAMD64=$GOAMD64_LEVEL (CPU: $(grep -m1 '^model name' /proc/cpuinfo | sed 's/.*: //'))"

# --- build -----------------------------------------------------------------

log "building tuned Linux/amd64 binary"
GOOS=linux GOARCH=amd64 GOAMD64="$GOAMD64_LEVEL" \
    "$GO_BIN" build -trimpath -ldflags "-s -w" -o vanityssh-go-linux-amd64 .

# Optional PGO step: --pgo (or VANITYSSH_PGO=1) runs the benchmark, captures a
# CPU profile, and rebuilds with -pgo=. Adds ~30-90s to the bootstrap but
# yields 5-15% extra throughput. Skip on a constrained VM where you just want
# a quick build.
DO_PGO=0
for arg in "$@"; do
    case "$arg" in
        --pgo|-p) DO_PGO=1 ;;
    esac
done
if [[ "${VANITYSSH_PGO:-0}" == "1" ]]; then DO_PGO=1; fi

if [[ "$DO_PGO" == "1" ]]; then
    log "PGO step: capturing CPU profile (this takes ~30-90s)"
    "$GO_BIN" test -run='^$' -bench=BenchmarkFindKeys -benchtime=5x \
        -cpuprofile=keygen.pprof ./keygen/
    cp keygen.pprof default.pgo
    log "rebuilding with -pgo=default.pgo"
    GOOS=linux GOARCH=amd64 GOAMD64="$GOAMD64_LEVEL" \
        "$GO_BIN" build -trimpath -pgo=default.pgo -ldflags "-s -w" \
        -o vanityssh-go-linux-amd64 .
    log "PGO build complete (profile: $(wc -c < default.pgo) bytes)"
fi

# Symlink for convenience: ./vanityssh
ln -sf vanityssh-go-linux-amd64 vanityssh

log "build complete:"
ls -la vanityssh-go-linux-amd64

# --- print usage hints -----------------------------------------------------

PHYS=""
if command -v lscpu >/dev/null 2>&1; then
    PHYS="$(lscpu -p=Core 2>/dev/null | grep -v '^#' | sort -u | wc -l)"
fi
[[ -n "$PHYS" && "$PHYS" -gt 0 ]] || PHYS="$(nproc)"

cat <<EOF

╔════════════════════════════════════════════════════════════════════╗
║  vanityssh-go is built and ready.                                  ║
╠════════════════════════════════════════════════════════════════════╣
║  Quick start:                                                      ║
║    ./vanityssh '<regex>'                                           ║
║                                                                    ║
║  Tuned for this VM ($PHYS physical cores):                         ║
║    GOMAXPROCS=$PHYS GOGC=400 GOMEMLIMIT=4GiB \\
║      ./vanityssh -j $PHYS -c '<regex>'                             ║
║                                                                    ║
║  Or use the Makefile target:                                       ║
║    make run-azure REGEX='<pattern>'                                ║
║                                                                    ║
║  Multi-NUMA boxes (≥64 vCPU): NUMA-pinned for +5-10% throughput:   ║
║    ./scripts/run-numa.sh '<regex>' -c                              ║
║                                                                    ║
║  Profile-Guided Optimization (+5-15% extra throughput):            ║
║    make pgo                                                        ║
║  …or re-run this script with --pgo to do it now.                   ║
╚════════════════════════════════════════════════════════════════════╝
EOF
