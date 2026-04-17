# Spec: Reduce Unwrap/Panic Count in Solver Crate

**Date:** 2026-04-14
**Repo:** AIRL
**Priority:** Low
**Status:** Ready for implementation

---

## Context

473 `unwrap()` calls and 164 `panic!()` calls across the codebase. Most are in test code or legitimate invariants, but `translate.rs` in the solver crate has multiple unwraps in translation logic that could encounter unexpected AST shapes from user code. A panic in the solver kills the whole compilation pipeline instead of gracefully falling back to runtime checking.

## Design

1. Audit unwraps in `airl-solver/src/translate.rs` — convert to `TranslationError` returns where the input could be user-controlled
2. Ensure Z3 translation failures degrade gracefully to "Unknown" (runtime check) rather than panicking
3. Leave test-code unwraps and construction-time panics alone — they're fine

## Files

- `crates/airl-solver/src/translate.rs` — primary target
- `crates/airl-solver/src/prover.rs` — secondary audit

## Testing

- Create fixtures with unusual AST shapes that previously triggered panics
- Verify they produce Unknown/warning instead of panic
- All existing Z3 tests must continue passing
