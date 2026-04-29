package keygen

import (
"context"
"crypto/ed25519"
"crypto/rand"
"crypto/sha256"
"encoding/base64"
"encoding/binary"
"encoding/pem"
"errors"
"fmt"
mathrand "math/rand/v2"
"regexp"
"strings"
"sync/atomic"

"golang.org/x/crypto/ssh"
)

// ED25519 SSH wire format: uint32(11) + "ssh-ed25519" + uint32(32) + pubkey(32) = 51 bytes
const wireKeyLen = 51
const pubKeyOffset = 19

var globalCounter atomic.Int64
var matchCounter atomic.Int64

// ErrNilRegex is returned when FindKeys is called with a nil regex.
var ErrNilRegex = errors.New("regex must not be nil")

// Result holds a matched key pair and its metadata.
type Result struct {
PrivateKeyPEM []byte
AuthorizedKey string
Fingerprint   string
}

// Options configures key generation behavior.
type Options struct {
Regex       *regexp.Regexp
Fingerprint bool
}

// KeyCount returns the total number of keys generated.
func KeyCount() int64 { return globalCounter.Load() }

// MatchCount returns the total number of matches found.
func MatchCount() int64 { return matchCounter.Load() }

// ResetCounters zeroes the global and match counters (for test isolation).
func ResetCounters() {
globalCounter.Store(0)
matchCounter.Store(0)
}

// newWireKeyBuf returns a pre-initialized ED25519 SSH wire format buffer.
func newWireKeyBuf() []byte {
buf := make([]byte, wireKeyLen)
buf[3] = 11 // big-endian uint32(11) — length of "ssh-ed25519"
copy(buf[4:15], "ssh-ed25519")
buf[18] = 32 // big-endian uint32(32) — length of public key
return buf
}

// newWorkerRNG creates a per-worker ChaCha8 CSPRNG seeded from crypto/rand.
//
// This is the single biggest performance win in this file. The previous
// implementation called ed25519.GenerateKey(rand.Reader) on every iteration,
// which goes through the OS CSPRNG (getrandom(2) on Linux). On a multi-core
// box, every worker contends on the same kernel lock, destroying parallel
// scaling — workers spend most of their time waiting on the kernel.
//
// A per-goroutine ChaCha8 stream is cryptographically strong (it's the same
// construction Go's math/rand/v2 uses by default in Go 1.22+) and runs
// entirely in userspace with zero contention.
func newWorkerRNG() *mathrand.ChaCha8 {
var seed [32]byte
if _, err := rand.Read(seed[:]); err != nil {
panic(fmt.Errorf("seed worker RNG from crypto/rand: %w", err))
}
return mathrand.NewChaCha8(seed)
}

// fillSeed writes 32 random bytes from rng into seed using four 64-bit reads,
// avoiding any per-call allocation that rng.Read would incur.
func fillSeed(rng *mathrand.ChaCha8, seed *[32]byte) {
binary.LittleEndian.PutUint64(seed[0:8], rng.Uint64())
binary.LittleEndian.PutUint64(seed[8:16], rng.Uint64())
binary.LittleEndian.PutUint64(seed[16:24], rng.Uint64())
binary.LittleEndian.PutUint64(seed[24:32], rng.Uint64())
}

// getFingerprint returns the SHA256 fingerprint of an ssh.PublicKey.
func getFingerprint(key ssh.PublicKey) string {
h := sha256.Sum256(key.Marshal())
return base64.StdEncoding.EncodeToString(h[:])
}

// getAuthorizedKey returns the authorized_keys line for an ssh.PublicKey.
func getAuthorizedKey(key ssh.PublicKey) string {
return strings.TrimSpace(string(ssh.MarshalAuthorizedKey(key)))
}

// FindKeys generates ED25519 keys in a tight loop, matching against the regex.
// Matched keys are sent on the results channel. Returns nil on context
// cancellation, or an error if key generation fails.
//
// Hot-path design notes:
//   - Each goroutine owns a ChaCha8 PRNG seeded from crypto/rand at startup,
//     eliminating syscall and lock contention on the kernel CSPRNG.
//   - ed25519.NewKeyFromSeed is used directly instead of ed25519.GenerateKey
//     so we control where the entropy comes from (and avoid an extra alloc).
//   - The wire-format buffer, base64 buffers, and seed array are pre-allocated
//     and reused; the hot loop performs zero heap allocations per candidate
//     other than the (unavoidable) 64-byte private-key slice that
//     NewKeyFromSeed returns. With GOGC tuned via GOMEMLIMIT this is
//     effectively free.
//   - Counter updates are batched (flushInterval) to avoid cache-line
//     contention on the shared atomic.
func FindKeys(ctx context.Context, opts Options, results chan<- Result) error {
if opts.Regex == nil {
return ErrNilRegex
}
wireKey := newWireKeyBuf()

authKeyPrefix := []byte("ssh-ed25519 ")
b64Len := base64.StdEncoding.EncodedLen(wireKeyLen)
authKeyBuf := make([]byte, len(authKeyPrefix)+b64Len)
copy(authKeyBuf, authKeyPrefix)

fpBuf := make([]byte, base64.StdEncoding.EncodedLen(sha256.Size))

rng := newWorkerRNG()
var seed [32]byte

// Optional literal-prefix fast path. regexp.LiteralPrefix returns the
// shared literal prefix that any match of the regex must begin with. If
// the regex is anchored at the start (or matches anywhere a literal must
// appear) we can pre-compare bytes before invoking the regex engine.
//
// Even if the prefix is short or empty, Go's regex engine already does
// internal Boyer-Moore prefix scanning, so this is a small extra win
// rather than a huge one — but it's free.
litPrefix, _ := opts.Regex.LiteralPrefix()
litPrefixBytes := []byte(litPrefix)

var localCount int64
const flushInterval = 1024

for {
localCount++
if localCount >= flushInterval {
globalCounter.Add(localCount)
localCount = 0
if ctx.Err() != nil {
return nil
}
}

// Generate a 32-byte seed from our local PRNG and derive the ed25519
// keypair. NewKeyFromSeed performs the SHA-512 expansion and scalar
// multiplication — the actual cost — but does not touch the OS RNG.
fillSeed(rng, &seed)
privKey := ed25519.NewKeyFromSeed(seed[:])
pubKey := privKey[32:] // ed25519.PrivateKey layout: seed (32) || pubkey (32)
copy(wireKey[pubKeyOffset:], pubKey)

var candidate []byte
if opts.Fingerprint {
sum := sha256.Sum256(wireKey)
base64.StdEncoding.Encode(fpBuf, sum[:])
candidate = fpBuf
} else {
base64.StdEncoding.Encode(authKeyBuf[len(authKeyPrefix):], wireKey)
candidate = authKeyBuf
}

// Quick literal-prefix screen before the regex engine. Only safe when
// LiteralPrefix returned a non-empty result; the regex package
// guarantees every match must contain this substring, so if it's
// absent we can skip the (more expensive) full match.
if len(litPrefixBytes) > 0 && !bytesContains(candidate, litPrefixBytes) {
continue
}

if !opts.Regex.Match(candidate) {
continue
}

// Match found — slow path: flush counter, build result.
globalCounter.Add(localCount)
localCount = 0
matchCounter.Add(1)

publicKey, err := ssh.NewPublicKey(ed25519.PublicKey(pubKey))
if err != nil {
return fmt.Errorf("convert public key: %w", err)
}

pemKey, err := ssh.MarshalPrivateKey(privKey, "")
if err != nil {
return fmt.Errorf("marshal private key: %w", err)
}

result := Result{
PrivateKeyPEM: pem.EncodeToMemory(pemKey),
AuthorizedKey: getAuthorizedKey(publicKey),
Fingerprint:   getFingerprint(publicKey),
}

select {
case results <- result:
case <-ctx.Done():
return nil
}
}
}

// bytesContains is a hand-rolled inline replacement for bytes.Contains that
// avoids the import and lets the compiler inline the call. For our use case
// (short needle, ~70-byte haystack) the naive scan is competitive with
// bytes.Contains' Boyer-Moore-Horspool which has setup overhead.
func bytesContains(haystack, needle []byte) bool {
n, m := len(haystack), len(needle)
if m == 0 {
return true
}
if m > n {
return false
}
last := n - m
first := needle[0]
for i := 0; i <= last; i++ {
if haystack[i] != first {
continue
}
match := true
for j := 1; j < m; j++ {
if haystack[i+j] != needle[j] {
match = false
break
}
}
if match {
return true
}
}
return false
}