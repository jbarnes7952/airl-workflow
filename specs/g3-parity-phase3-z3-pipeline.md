# Spec: Wire Z3 into g3 Pipeline + Opcode Elision

**Date:** 2026-04-15
**Repo:** AIRL
**Priority:** Critical
**Status:** Blocked by Phase 2

---

## Context

Phase 2 creates z3_bridge.airl. This phase wires it into the compilation pipeline and implements opcode elision for proven contracts.

## Design

### Pipeline change in `bootstrap/driver.airl`
After typecheck, before bc_compiler:
1. Collect all defns with `:requires` or `:ensures`
2. For each, call `z3-verify-function` from z3_bridge
3. Build proof-results map: `fn-name → "proven" | "disproven" | "unknown"`
4. Pass map to bc_compiler

### Opcode elision in `bootstrap/bc_compiler.airl`
Modify `bc-compile-function-ext` to accept proof-results map:
- Module verify-level `"proven"` + all contracts proven → skip assertion opcodes
- Module verify-level `"proven"` + any contract unprovable → **hard compile error**
- Module verify-level `"checked"` + all proven → skip assertion opcodes (optimization)
- Module verify-level `"checked"` + unknown → warn, keep runtime opcodes
- Module verify-level `"trusted"` → skip (already from Phase 1)

### Fixpoint consideration
g3's own contracts must all prove or modules must be `:verify checked`. Before enabling:
1. Run Z3 on all g3 bootstrap source contracts
2. Identify any Unknown results
3. Either fix the contracts or mark those modules `:verify checked`

## Files
- `bootstrap/driver.airl`
- `bootstrap/bc_compiler.airl`

## Testing
- Program with `:verify proven` and provable contracts → compiles with zero assertion opcodes
- Program with `:verify proven` and unprovable contract → compile error
- Program with `:verify checked` and unknown contract → warning + runtime assertions
- Fixpoint passes
- Full cargo test passes (Rust pipeline unchanged)
