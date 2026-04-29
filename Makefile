.PHONY: build build-fast test vet clean bench bench-cpu run-azure

# Standard build.
build:
	go build -trimpath ./...

# Performance-tuned build for Linux/amd64 deployment (Azure VMs).
#
# - PGO would go here if we shipped a default.pgo (see "make pgo" below).
# - GOAMD64=v3 enables AVX2 and BMI2 codegen — every Azure Dv5/Ev5/Fsv2/HBv4
#   SKU supports this. v4 (AVX-512) works on Ev4/Ev5/HBv3/HBv4 but not on
#   older B/D-series, so v3 is the safe default.
# - -trimpath strips local paths for reproducible builds.
# - -ldflags "-s -w" drops the symbol table and DWARF info (smaller binary).
build-fast:
	GOOS=linux GOARCH=amd64 GOAMD64=v3 \
	go build -trimpath -ldflags "-s -w" -o vanityssh-go-linux-amd64 .

# Aggressive AVX-512 build — only run this on Ev4+/HBv3+/Sapphire Rapids.
build-avx512:
	GOOS=linux GOARCH=amd64 GOAMD64=v4 \
	go build -trimpath -ldflags "-s -w" -o vanityssh-go-linux-amd64-v4 .

test:
	go test -race ./...

vet:
	go vet ./...

# Throughput benchmark (single + multi-worker scaling).
bench:
	go test -run=^$$ -bench=BenchmarkFindKeys -benchtime=1x ./keygen/

# Generate a PGO profile by running the benchmark with CPU profiling, then
# rebuild using the profile. Typical 5-15% extra speedup on the hot loop.
bench-cpu:
	go test -run=^$$ -bench=BenchmarkFindKeys -benchtime=5x \
		-cpuprofile=keygen.pprof ./keygen/

# Build a PGO-tuned production binary in the same shape as build-fast.
# Workflow: bench captures a CPU profile representative of the hot loop,
# we rename it to default.pgo (Go's auto-detected default), then rebuild
# the Linux/amd64 binary with GOAMD64=v3 and -pgo=auto. Typical extra
# speedup: 5-15% on top of build-fast.
pgo: bench-cpu
	cp keygen.pprof default.pgo
	GOOS=linux GOARCH=amd64 GOAMD64=v3 \
	go build -trimpath -pgo=default.pgo -ldflags "-s -w" \
		-o vanityssh-go-linux-amd64 .
	@echo
	@echo "PGO build complete: vanityssh-go-linux-amd64"
	@echo "Profile used: default.pgo ($$(wc -c < default.pgo) bytes)"

clean:
	rm -f vanityssh-go vanityssh-go-linux-amd64 vanityssh-go-linux-amd64-v4 \
		keygen.pprof default.pgo

# Run with all the right knobs for a big Azure VM. Usage:
#   make run-azure REGEX='^ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI[A-Z]{4}'
#
# Knobs explained:
# - GOMAXPROCS = physical cores (HT/SMT actively hurts ed25519 keygen
#   throughput because it's compute-bound on the AES/SHA units).
# - GOGC=400 lets the GC run less often. The hot loop has near-zero
#   allocations so this has tiny effect, but every bit helps.
# - GOMEMLIMIT prevents OOM on huge VMs while letting GOGC stay aggressive.
# - taskset/numactl pin the process to one NUMA node — on >= 64 vCPU SKUs
#   (HBv4, Ev5-96, etc.) cross-socket cache-line bouncing is real. For
#   max throughput, run one process per NUMA node and let the kernel keep
#   them isolated.
# Detect physical cores. Falls back to sysctl on macOS, then nproc, then 1.
# (`#` would terminate the recipe if unescaped, hence \#.)
PHYSCORES := $(shell { lscpu -p=Core 2>/dev/null | grep -v '^\#' | sort -u | wc -l; } 2>/dev/null \
|| sysctl -n hw.physicalcpu 2>/dev/null \
|| nproc 2>/dev/null \
|| echo 1)
run-azure:
	@if [ -z "$(REGEX)" ]; then echo "usage: make run-azure REGEX='<pattern>'"; exit 1; fi
	GOMAXPROCS=$(PHYSCORES) GOGC=400 GOMEMLIMIT=4GiB \
		./vanityssh-go-linux-amd64 --jobs $(PHYSCORES) -c '$(REGEX)'