# Spec: g3 Z3 Bridge via extern-c

**Date:** 2026-04-15
**Repo:** AIRL
**Priority:** Critical
**Status:** Ready for implementation

---

## Context

g3 has no static contract verification. libz3 4.8.12 is installed at `/usr/lib/x86_64-linux-gnu/libz3.so` with C headers at `/usr/include/z3_api.h`. g3 can call C functions via extern-c.

## Design

### New file: `bootstrap/z3_bridge.airl`

1. **extern-c declarations** for Z3 C API:
   - Context management: Z3_mk_config, Z3_mk_context, Z3_del_context
   - Solver: Z3_mk_solver, Z3_del_solver, Z3_solver_assert, Z3_solver_check
   - Sorts: Z3_mk_int_sort, Z3_mk_bool_sort, Z3_mk_real_sort
   - Constants: Z3_mk_const, Z3_mk_int, Z3_mk_true, Z3_mk_false, Z3_mk_string_symbol
   - Arithmetic: Z3_mk_add, Z3_mk_sub, Z3_mk_mul, Z3_mk_div, Z3_mk_mod
   - Comparison: Z3_mk_lt, Z3_mk_le, Z3_mk_gt, Z3_mk_ge, Z3_mk_eq
   - Logic: Z3_mk_and, Z3_mk_or, Z3_mk_not, Z3_mk_implies, Z3_mk_ite

2. **AIRL-to-Z3 translator** (mirrors crates/airl-solver/src/translate.rs):
   - Walk `:requires`/`:ensures` AST clause expressions
   - Declare Z3 constants for function parameters (typed from `:sig`)
   - Translate AIRL operators → Z3 API calls
   - Start with Int/Bool sorts only

3. **Verification function**: `z3-verify-function(name, params, sig, requires, ensures)` → `"proven"` | `"disproven"` | `"unknown"`
   - Create context + solver
   - Assert: params satisfy types
   - Assert: requires hold
   - Assert: NOT ensures (negation)
   - Check: UNSAT → proven, SAT → disproven, otherwise → unknown

### Build change: `scripts/build-g3.sh`
Add `-lz3` to linker flags.

## Files
- `bootstrap/z3_bridge.airl` (new)
- `scripts/build-g3.sh` — add -lz3

## Testing
- Unit test: verify a simple contract `(defn add :sig [(a : Int) (b : Int) -> Int] :requires [(>= a 0)] :ensures [(>= result 0)] :body (+ a b))` — should return "unknown" (can't prove without knowing b)
- Unit test: `(defn pos :sig [(x : Int) -> Int] :requires [(> x 0)] :ensures [(> result 0)] :body x)` — should return "proven"
- Unit test: `(defn bad :sig [(x : Int) -> Int] :requires [(> x 0)] :ensures [(< result 0)] :body x)` — should return "disproven"
- g3 must still build and fixpoint pass (z3_bridge not wired into pipeline yet)
