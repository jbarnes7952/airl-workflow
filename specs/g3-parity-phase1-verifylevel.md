# Spec: g3 VerifyLevel Enforcement

**Date:** 2026-04-15
**Repo:** AIRL
**Priority:** Critical
**Status:** Ready for implementation

---

## Context

g3 parses `(module :verify level)` syntax but discards the verify-level in bc_compiler.airl:1556. Trusted modules still get runtime contract checks. This must be fixed so `:verify trusted` skips assertions.

## Design

1. `bc-split-loop` (line 1556): Capture the verify-level field from `ASTModule` instead of discarding with `_`. Thread it through the defn collection.
2. `bc-compile-defns` / `bc-compile-fn-with-prefix`: Accept and propagate a verify-level parameter.
3. `bc-compile-function-ext` (lines 1391/1402): Conditionally emit contract assertions:
   - `"trusted"` → skip both `bc-emit-contract-assertions` calls
   - `"checked"` / `"proven"` → emit as today
   - Default (no module) → `"checked"`

## Files
- `bootstrap/bc_compiler.airl` — primary target

## Testing
- Create test AIRL file with `(module trusted-test :verify trusted ...)` containing a function with a failing `:requires` contract — verify it compiles and runs without assertion failure
- Create test with `(module checked-test :verify checked ...)` — verify assertion fires at runtime
- Fixpoint must pass (g3 modules don't use `:verify trusted`)
