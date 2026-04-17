# Spec: g3 Builtin Type Parity

**Date:** 2026-04-15
**Repo:** AIRL
**Priority:** Medium
**Status:** Ready for implementation

---

## Context

g3's typecheck.airl has 68 typed builtins. The Rust checker has 100+. Gap: crypto (sha256, hmac), networking (tcp-*), threading (spawn, channel-*), bytes, compression, path/regex. Also `+` accepts any types instead of Int/Float/String overloads.

## Design

1. Read `crates/airl-types/src/checker.rs` to get the full list of Rust-side typed builtins
2. Add missing builtins to `bootstrap/typecheck.airl` `make-builtin-env` function (lines 36-125)
3. Tighten `+` from `(TyVar "a") -> (TyVar "a")` to proper overloads matching Rust
4. Verify g3's own source passes stricter type rules

## Files
- `bootstrap/typecheck.airl` — builtin registration

## Testing
- g3 builds with stricter types (fixpoint passes)
- Test files with wrong-type builtin calls produce type errors
