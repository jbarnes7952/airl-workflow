# Spec: g3 Z3 Proof Disk Cache

**Date:** 2026-04-15
**Repo:** AIRL
**Priority:** High
**Status:** Ready for implementation

---

## Context

Z3 calls dominate g3 compile time. Every function with contracts gets Z3-verified on every build. The Rust pipeline has a content-addressed disk cache at `.airl-z3-cache` (NDJSON, keyed by function hash). g3 needs the same.

## Design

### New file: `bootstrap/z3_cache.airl`

1. Hash function: content-address by `(name, params, body-hash, requires, ensures)` — use SHA256 or simpler string hash
2. Cache format: NDJSON at `.airl-z3-cache` — one line per entry: `{"hash":"...","result":"proven|disproven|unknown"}`
3. On verification: check cache first. If hit with matching hash, skip Z3 call. If miss, run Z3, write result.
4. Wire into `g3_compiler.airl`'s `g3-compile-source-with-z3` — check cache before calling `z3-verify-function`

## Files
- `bootstrap/z3_cache.airl` (new)
- `bootstrap/g3_compiler.airl` — integrate cache lookup

## Testing
- First build: all Z3 calls run, cache populated
- Second build (no changes): all Z3 calls skipped (cache hits)
- Modify one contract: only that function re-verified
- Fixpoint passes
