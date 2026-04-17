# Spec: Type 45+ Untyped Builtins

**Date:** 2026-04-14
**Repo:** AIRL
**Priority:** Low
**Status:** Ready for implementation

---

## Context

45+ builtins are registered as `TypeVar("builtin")` with no compile-time type checking. Type errors in calls to these builtins are only caught at runtime via panics. Documented in CLAUDE.md known issue #3.

## Design

1. Incrementally add proper type signatures for high-frequency builtins (start with list ops, string ops, map ops)
2. No need to do all 150 at once — prioritize by usage frequency in stdlib and test fixtures
3. Each batch should include test fixtures in `tests/fixtures/type_errors/` for the newly-typed builtins
4. Update CLAUDE.md known issue #3 with remaining count as progress is made

## Files

- `crates/airl-types/src/checker.rs` — builtin type registration

## Testing

- For each newly-typed builtin: fixture with correct usage (should pass) and incorrect usage (should produce type error)
- All existing tests must continue passing
