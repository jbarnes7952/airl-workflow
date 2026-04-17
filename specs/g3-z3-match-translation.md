# Spec: g3 Z3 Match Expression Translation

**Date:** 2026-04-15
**Repo:** AIRL
**Priority:** Low (feature parity, niche usage)
**Status:** Ready for implementation
**Depends on:** g3-z3-real-string-sorts (for Real match arms)

---

## Context

The Rust Z3 translator handles `match` expressions in contracts by compiling them to Z3 ITE (if-then-else) chains. Three sort-specific implementations exist: `translate_match_bool`, `translate_match_int`, `translate_match_real` (translate.rs:1028-1220). Pattern types supported: integer literals, boolean literals, wildcard (`_`), and binding patterns.

The g3 Z3 bridge has no match translation. Contracts containing match expressions return "unknown".

Example contract that needs this:
```airl
:ensures [(match result
            (0 false)
            (_ true))]
```

## Design

### ITE Chain Construction

Match → ITE is straightforward: each arm becomes an `if condition then arm-body else (rest)`, built right-to-left (last arm is the base case, first arm is the outermost ITE).

In `z3_bridge_g3.airl`, add `z3-translate-match`:

```
(defn z3-translate-match
  :sig [(ctx : _) (scrutinee-ast : _) (arms : List) (param-map : List) (int-sort : _) -> _]
  :body
    ;; arms is a list of (ASTMatchArm pattern body)
    ;; Build ITE chain from right to left
    ...)
```

### Pattern Translation

For each arm pattern, generate a Z3 Bool condition:

| Pattern AST | Z3 Condition |
|------------|-------------|
| `(ASTInt n)` | `(airl_z3_mk_eq ctx scrutinee (airl_z3_mk_int_val ctx n int-sort))` |
| `(ASTBool b)` | `(airl_z3_mk_eq ctx scrutinee (if b (airl_z3_mk_true ctx) (airl_z3_mk_false ctx)))` |
| `(ASTSymbol "_")` | `(airl_z3_mk_true ctx)` — wildcard matches everything |
| `(ASTSymbol name)` | `(airl_z3_mk_true ctx)` — binding pattern, matches everything; bind `name` to scrutinee in param-map before translating arm body, restore after |

### Binding Pattern Scope

When a binding pattern is encountered:
1. Save previous value of `name` in param-map (if any)
2. Add `name → scrutinee-z3-ast` to param-map
3. Translate arm body
4. Restore previous value (or remove if none)

This matches Rust's save/restore approach in `translate_match_int` etc.

### Sort Inference

The Rust translator has separate match functions per sort. g3's translator is dynamically typed, so `z3-translate-match` handles all sorts uniformly — the scrutinee and arm bodies are Z3 AST nodes whose sort is already determined. The ITE combiner (`airl_z3_mk_ite`) works across sorts.

## Files

- `bootstrap/z3_bridge_g3.airl` — add `z3-translate-match`, wire into `z3-translate-ast-expr` for `ASTMatch` nodes

No Rust-side changes needed — `airl_z3_mk_ite` and `airl_z3_mk_eq` already exist.

## Testing

- AIRL test: match with integer literal patterns → proven/disproven
- AIRL test: match with wildcard → always-true base case
- AIRL test: match with binding pattern referencing bound var in body
- AIRL test: nested match (match inside match arm body)
- Fixpoint: safe — g3 source doesn't use match in contracts

## Bump

Patch — additive capability, no breaking changes.
