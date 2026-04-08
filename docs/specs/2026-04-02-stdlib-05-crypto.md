# Spec 05: Crypto Standard Library in AIRL

**Depends on:** Spec 01 (byte primitives)
**Repo:** AIRL (stdlib + builtin removal)
**Bump:** minor
**Removes:** 10 builtins

## Goal

Rewrite SHA-256, SHA-512, HMAC, and PBKDF2 in pure AIRL using byte-array primitives.

## Functions

### SHA-256 (stdlib/crypto/sha256.airl)
- `sha256` — String → hex String
- `sha256-bytes` — Bytes → Bytes (raw 32-byte digest)
- Implementation: standard FIPS 180-4. ~150 LOC in most languages.
- Requires: `bytes-alloc`, `bytes-get`, `bytes-set!`, `bitwise-and/or/xor/shr`
- Note: bit rotation uses `(bitwise-or (bitwise-shr x n) (bitwise-shl x (- 32 n)))`

### SHA-512 (stdlib/crypto/sha512.airl)
- `sha512` — String → hex String
- `sha512-bytes` — Bytes → Bytes (raw 64-byte digest)
- Same algorithm family, 64-bit words. Requires 64-bit bitwise ops (already available).

### HMAC (stdlib/crypto/hmac.airl)
- `hmac-sha256`, `hmac-sha256-bytes` — HMAC using SHA-256
- `hmac-sha512`, `hmac-sha512-bytes` — HMAC using SHA-512
- Implementation: RFC 2104. ~30 LOC. Trivial wrapper:
  ```
  HMAC(key, msg) = SHA(key⊕opad ‖ SHA(key⊕ipad ‖ msg))
  ```

### PBKDF2 (stdlib/crypto/pbkdf2.airl)
- `pbkdf2-sha256` — key derivation with SHA-256
- `pbkdf2-sha512` — key derivation with SHA-512
- Implementation: RFC 2898. Iterative HMAC. ~40 LOC.

## Performance Consideration

AIRL SHA-256 will be ~10-20x slower than Rust+SIMD. For AIRL_castle's SASL/SCRAM authentication:
- Input: password + salt (~100 bytes)
- PBKDF2 iterations: typically 4096
- Time with Rust: ~2ms
- Estimated time with AIRL: ~20-40ms

This is acceptable for a one-time auth handshake. Not acceptable for bulk hashing — but nobody in the ecosystem does that.

If performance becomes an issue later, the `extern-c` escape hatch remains available. The AIRL implementation is the default; users can link a fast C version if needed.

## Testing

- Test vectors from NIST (SHA-256, SHA-512)
- Test vectors from RFC 4231 (HMAC)
- Test vectors from RFC 6070 (PBKDF2)
- Round-trip: AIRL_castle SASL/SCRAM auth against a real Kafka broker
- Regression: `kafka_sdk_bench` with SASL enabled

## Acceptance

- `stdlib/crypto/` contains sha256.airl, sha512.airl, hmac.airl, pbkdf2.airl
- All NIST/RFC test vectors pass
- AIRL_castle SCRAM auth works against Kafka
- 10 Rust builtins removed from `airl-rt`
