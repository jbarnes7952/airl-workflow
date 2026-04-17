# Spec: g3 Strict Verify Mode + Counterexample Reporting

**Date:** 2026-04-15
**Repo:** AIRL
**Priority:** Medium (feature parity + developer experience)
**Status:** Ready for implementation
**Depends on:** None

---

## Context

The Rust compiler supports two features that g3 lacks:

### 1. `AIRL_STRICT_VERIFY` / `--strict` flag

In `pipeline.rs:193-209`, when `AIRL_STRICT_VERIFY` is set, all verify levels are overridden to `Proven`. This means every function with contracts must have them statically verified — any "unknown" Z3 result is a hard compile error. This is critical for release builds and CI where you want to ensure no contract is left to runtime checking.

g3 has no equivalent. The verify level always comes from `(module :verify X)` with no override mechanism.

### 2. Counterexample Reporting

When Z3 disproves a contract (SAT result), the Rust compiler reports the counterexample model — showing which input values violate the contract:

```
error: contract disproven for `withdraw`: requires (>= balance amount)
  counterexample: balance = 0, amount = 5
```

g3 currently just says `"Z3 contract violation: function 'X' has a disproven contract"` with no model.

## Design

### Part A: Strict Verify Mode

In `bootstrap/g3_compiler.airl`, check for `AIRL_STRICT_VERIFY` environment variable at compile startup:

```airl
(let (strict : Bool (= (getenv "AIRL_STRICT_VERIFY") (Ok "1")))
  ...)
```

Thread `strict` through to `bc-compile-defns-prefixed-with-proofs`. When `strict` is true, override all verify-level values to `"proven"` before compilation:

```airl
(let (effective-level : String (if strict "proven" verify-level))
  ...)
```

This means:
- `"trusted"` modules are still `"proven"` under strict (contracts must prove, not be trusted)
- `"checked"` modules are `"proven"` under strict (no runtime fallback allowed)
- Unknown Z3 results are hard errors under strict (matching Rust behavior)

### Part B: Counterexample Reporting

Add to `z3.rs`:
- `airl_z3_solver_get_model(ctx, solver)` — wraps `Z3_solver_get_model`, returns opaque model handle
- `airl_z3_model_to_string(ctx, model)` — wraps `Z3_model_to_string`, returns the model as a human-readable string

Register both in `pipeline.rs` and `bytecode_marshal.rs`.

In `z3_bridge_g3.airl`, modify `z3-verify-function`:

Currently when solver returns SAT (disproven):
```airl
(if (= check-result 1)  ;; SAT = disproven
    "disproven"
    ...)
```

Change to:
```airl
(if (= check-result 1)  ;; SAT = disproven
    (let (model : _ (airl_z3_solver_get_model ctx solver))
      (let (model-str : String (airl_z3_model_to_string ctx model))
        (str "disproven:" model-str)))
    ...)
```

In `bc_compiler.airl`, when proof-result starts with `"disproven:"`, extract the model string for the error message:

```
Z3 contract violation: function 'withdraw' has a disproven contract
  counterexample: balance -> 0, amount -> 5
```

## Files

- `bootstrap/g3_compiler.airl` — read `AIRL_STRICT_VERIFY`, thread through verify map override
- `bootstrap/bc_compiler.airl` — accept strict flag, override verify levels; parse "disproven:model" for error messages
- `bootstrap/z3_bridge_g3.airl` — extract model on SAT result
- `crates/airl-rt/src/z3.rs` — 2 new extern-c wrappers (get_model, model_to_string)
- `crates/airl-driver/src/pipeline.rs` — 2 new `register_extern_c` calls
- `crates/airl-runtime/src/bytecode_marshal.rs` — 2 new `register_extern_c` calls

## Testing

- Test: compile with `AIRL_STRICT_VERIFY=1` and a `"checked"` module with unprovable contract → hard error
- Test: compile with `AIRL_STRICT_VERIFY=1` and a `"trusted"` module → contracts must prove (not skipped)
- Test: disproven contract prints counterexample values in error message
- Test: without `AIRL_STRICT_VERIFY`, behavior is unchanged (checked = runtime fallback)
- Fixpoint: **risk** — if g3's own contracts include any "unknown" results, strict mode on g3 self-compile would fail. Must verify g3's own contracts all prove first, OR only enable strict for user code (not self-compilation). Recommend: g3 self-compile ignores `AIRL_STRICT_VERIFY` (bootstrap is always `"checked"`).

## Bump

Patch — additive capability, no breaking changes.
