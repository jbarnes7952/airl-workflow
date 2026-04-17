# Spec: Expand Z3 Contract Test Coverage

**Date:** 2026-04-14
**Repo:** AIRL
**Priority:** Medium
**Status:** Ready for implementation

---

## Context

The Z3/contract system has only 7 fixture files:
- 1 in `z3_proven/` (basic addition proof)
- 2 in `contract_disproven/` (bad ensures)
- 4 in `contract_errors/` (runtime violations)

This is thin coverage for a verification system. Key untested scenarios:

1. No fixture tests for VerifyLevel (Proven, Trusted, Checked)
2. No fixture tests for opcode elision (proven contracts skip runtime checks)
3. No fixture tests for DiskCache behavior
4. No fixture tests for `forall`/`exists` quantifiers in contracts
5. No fixture tests for `match` in contracts
6. No fixture tests for `if`/`let` in contracts
7. No negative test for ContractUnprovable (Unknown/TranslationError in Proven mode)
8. No multi-function test (function A's contract depends on function B)
9. No test exercising counterexample extraction accuracy
10. The fixpoint smoke test doesn't exercise contracts at all

## Design

### New fixture files

**`z3_proven/` (should-pass, verify Z3 marks as proven):**
- `z3_proven_arithmetic.airl` — multiplication, division, modulo contracts
- `z3_proven_comparison.airl` — min/max/clamp/abs with ite contracts
- `z3_proven_forall.airl` — quantified contract (forall x: ...)
- `z3_proven_match.airl` — match-based function with proven ensures
- `z3_proven_let.airl` — let-binding in contract clause

**`contract_disproven/` (should-fail at compile time):**
- `disproven_off_by_one.airl` — `(ensures (>= result 1))` on body that can return 0
- `disproven_with_counterexample.airl` — verify counterexample is present in error message
- `disproven_invariant.airl` — invariant violated by body

**`contract_errors/` (should-fail at runtime):**
- `ensures_violation.airl` — ensures fails at runtime (Z3 couldn't translate)
- `multi_clause_violation.airl` — one of multiple ensures clauses fails

**`verify_level/` (new directory):**
- `trusted_skips_z3.airl` — function in `(module :verify Trusted)`, bad contract, should NOT error
- `proven_rejects_unknown.airl` — function in `(module :verify Proven)` with untranslatable contract, should error
- `checked_warns_unknown.airl` — same contract in `(module :verify Checked)`, should warn but succeed

**`contract_elision/` (new directory — verify opcode behavior):**
- Tested via Rust harness: compile a proven function, inspect bytecode, assert no `AssertEnsures` opcode present
- Compile an unproven function, inspect bytecode, assert `AssertEnsures` IS present

### Fixpoint smoke test

Add at least one function with a provable contract to `fixpoint_smoke.airl`:
```airl
(defn checked-add
  :sig [(a : i32) (b : i32) -> i32]
  :ensures [(= result (+ a b))]
  :body (+ a b))
```
And call it, verifying the result. This ensures the fixpoint build exercises contracts.

## Testing

This spec IS the testing spec — success criteria is all new fixtures passing.
