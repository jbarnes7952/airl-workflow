# Spec: g3 Z3 Quantifier Translation (forall/exists)

**Date:** 2026-04-15
**Repo:** AIRL
**Priority:** Medium (feature parity)
**Status:** Ready for implementation
**Depends on:** g3-z3-real-string-sorts (for Real sort parameters in quantifiers)

---

## Context

The Rust compiler's Z3 translator handles `forall` and `exists` quantified expressions in contracts via `translate_quantifier` (translate.rs:843). This enables contracts like:

```airl
:ensures [(forall (i : Int) (where (and (>= i 0) (< i (length result))))
            (> (at result i) 0))]
```

The g3 Z3 bridge has no quantifier support — any contract using `forall` or `exists` returns "unknown" and falls back to runtime checking.

### Z3 C API for Quantifiers

The relevant C functions are:
- `Z3_mk_forall_const(ctx, weight, num_bound, bound_consts, num_patterns, patterns, body)` — universal quantifier
- `Z3_mk_exists_const(ctx, weight, num_bound, bound_consts, num_patterns, patterns, body)` — existential quantifier

These take an array of bound constants and a body formula. Weight is 0 (default). Patterns can be empty (no triggers).

The complication is **arrays**: both functions take `Z3_app const bound[]` — an array of Z3 AST nodes. The current g3 Z3 bridge passes individual values, not arrays. We need an array-passing mechanism.

## Design

### Approach: Pack/Unpack Array via Helper

Add to `z3.rs`:
- `airl_z3_mk_forall_const1(ctx, bound_var, body)` — single-variable universal quantifier (covers 95%+ of real usage). Internally constructs the 1-element array and calls `Z3_mk_forall_const`.
- `airl_z3_mk_exists_const1(ctx, bound_var, body)` — single-variable existential.
- `airl_z3_mk_forall_const2(ctx, bound_var1, bound_var2, body)` — two-variable universal (for `(forall (i : Int) (j : Int) ...)`)
- `airl_z3_mk_exists_const2(ctx, bound_var1, bound_var2, body)` — two-variable existential.

This avoids the array-passing problem entirely. 1- and 2-variable quantifiers cover effectively all real-world contracts. If 3+ are ever needed, add `_const3` later.

Register all four in `pipeline.rs` and `bytecode_marshal.rs`.

### g3 Translator Changes

In `z3_bridge_g3.airl`, extend `z3-translate-ast-expr` to handle AST nodes representing `forall`/`exists`:

The AIRL parser represents quantifiers as:
```
(ASTCall "forall" [(ASTParam name type) guard-or-nil body])
```
or possibly as a special AST node. Check `bootstrap/parser.airl` for exact representation.

Translation logic (matching Rust's `translate_quantifier`):
1. Extract parameter name and type from the AST
2. Create a Z3 constant for the bound variable: `(z3-make-named-const ctx name (z3-sort-for-type ctx type))`
3. Temporarily bind the variable name in the parameter map
4. Translate the body (and guard if present) to Z3 Bool
5. If guard exists:
   - forall: `(airl_z3_mk_implies ctx guard body)` then `(airl_z3_mk_forall_const1 ctx bound-var formula)`
   - exists: `(airl_z3_mk_and2 ctx guard body)` then `(airl_z3_mk_exists_const1 ctx bound-var formula)`
6. If no guard: `(airl_z3_mk_forall_const1 ctx bound-var body)` / `exists` variant
7. Restore previous variable binding (scope hygiene)

### Shadowing

If a quantifier variable shadows an outer binding (same name), the Rust translator generates a unique Z3 name (`name_qN`). g3 should do the same — append a counter suffix to avoid Z3 name collisions.

## Files

- `crates/airl-rt/src/z3.rs` — 4 new extern-c wrappers (forall/exists x 1-var/2-var)
- `crates/airl-driver/src/pipeline.rs` — 4 new `register_extern_c` calls
- `crates/airl-runtime/src/bytecode_marshal.rs` — 4 new `register_extern_c` calls
- `bootstrap/z3_bridge_g3.airl` — quantifier translation in `z3-translate-ast-expr`

## Testing

- AIRL test: `(forall (x : Int) (where (> x 0)) (> (* x x) 0))` → proven
- AIRL test: `(exists (x : Int) (= (* x x) 4))` → proven (x=2 is witness)
- AIRL test: `(forall (x : Int) (> x 0))` → disproven (counterexample: x=0)
- Shadowing test: nested quantifiers with same variable name
- Fixpoint: safe — g3's own contracts don't use quantifiers

## Bump

Patch — additive capability, no breaking changes.
