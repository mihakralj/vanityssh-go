package keygen

import (
"context"
"fmt"
"regexp"
"runtime"
"testing"
"time"
)

func benchmarkFindKeysN(b *testing.B, workers int) {
b.Helper()
ResetCounters()
re := regexp.MustCompile(`THIS_PATTERN_WILL_NEVER_MATCH_ANYTHING_XYZZY`)
results := make(chan Result, workers*16)

ctx, cancel := context.WithCancel(context.Background())
defer cancel()

for range workers {
go func() { _ = FindKeys(ctx, Options{Regex: re}, results) }()
}

// Warm up.
time.Sleep(100 * time.Millisecond)
start := KeyCount()
t0 := time.Now()

b.ResetTimer()
time.Sleep(2 * time.Second)
b.StopTimer()

delta := KeyCount() - start
elapsed := time.Since(t0)
cancel()

b.ReportMetric(float64(delta)/elapsed.Seconds(), "keys/s")
b.ReportMetric(float64(delta)/elapsed.Seconds()/float64(workers), "keys/s/worker")
}

// BenchmarkFindKeys runs single-threaded (baseline) and at NumCPU workers
// to expose how well parallelism scales.
func BenchmarkFindKeys(b *testing.B) {
for _, n := range []int{1, 2, 4, runtime.NumCPU()} {
b.Run(fmt.Sprintf("workers=%d", n), func(b *testing.B) {
benchmarkFindKeysN(b, n)
})
}
}
