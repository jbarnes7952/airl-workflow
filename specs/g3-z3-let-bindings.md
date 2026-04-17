# Spec: g3 Z3 Let Binding Translation

**Date:** 2026-04-15
**Repo:** AIRL
**Priority:** Low-Medium (feature parity, readability enabler)
**Status:** Ready for implementation
**Depends on:** None (builds on existing z3_bridge_g3.airl)

---

## Context

The Rust Z3 translator handles `let` bindings in contracts via `push_let_bindings()` (translate.rs:156-237) and `pop_let_bindings()` (translate.rs:240-278). This enables readable complex contracts:

```airl
:ensures [(let (sum (+ a b))
            (and (> sum 0) (< sum 100)))]
```

The `ExprKind::Let` case appears in all four sort translators:
- `translate_int` (line 381-386)
- `translate_bool` (line 512-517)
- `translate_real` (line 642-647)
- `translate_string` (line 713-718)

Each follows the same pattern:
1. `push_let_bindings(bindings)` — for each binding, translate the initializer, save previous value in scope map, insert new binding
2. Translate the body expression
3. `pop_let_bindings(bindings)` — restore all previous values (or remove if none existed)

The g3 Z3 bridge's `z3-translate-ast-expr` has no `ASTLet` case — line 425 hits the default branch and returns 0, which propagates as "unknown".

## Design

### Scope Management

The g3 translator already uses `param-map` (a list of `(name z3-ast)` pairs) for variable bindings. Let bindings use the same mechanism with save/restore:

```airl
;; In z3-translate-ast-expr, add ASTLet case:
;;
;; (ASTLet bindings body)
;; where bindings is a list of (ASTLetBinding name init-expr)
;;
;; 1. For each binding:
;;    a. Translate init-expr to Z3 AST using current param-map
;;    b. Save current value of name in param-map (if any) to a restore list
;;    c. Add (name translated-init) to param-map
;; 2. Translate body with updated param-map
;; 3. For each binding (reverse order):
;;    a. Restore previous value from restore list (or remove binding)
;; 4. Return translated body
```

### Sequential vs Parallel Bindings

AIRL `let` bindings are sequential — each binding can reference earlier bindings in the same `let`:

```airl
(let (x (+ a 1))
  (let (y (* x 2))
    (> y 0)))
```

The Rust translator's `push_let_bindings` processes bindings in order, so each initializer sees the previous bindings. g3 must do the same — translate each binding's initializer with the param-map that includes all prior bindings from the same let.

**Note:** g3's parser represents `let` as nested single-binding lets (see `feedback_g3_let_binding.md` memory — sequential bindings see nil unless nested). The AST will be `(ASTLet name init (ASTLet name2 init2 body))`. The implementation handles this naturally since each ASTLet has exactly one binding.

### Sort Inference

The translated initializer's Z3 sort determines which sort the binding has. No explicit sort annotation needed — Z3 infers from the expression. When the body is translated, references to the bound name look up the Z3 AST from param-map, which already carries the correct sort.

## Files

- `bootstrap/z3_bridge_g3.airl` — add `ASTLet` handling in `z3-translate-ast-expr` with param-map save/restore

No Rust-side changes needed — all required Z3 operations (mk_eq, mk_add, etc.) already exist.

## Testing

- AIRL test: `:ensures [(let (sum (+ a b)) (> sum 0))]` with a=3, b=4 → proven
- AIRL test: `:ensures [(let (sum (+ a b)) (< sum 0))]` with a=3, b=4 → disproven
- AIRL test: nested let — `(let (x ...) (let (y (+ x 1)) (> y x)))` → proven
- AIRL test: let with shadowing — outer `x` restored after inner let scope exits
- AIRL test: let binding used in boolean context — `(let (ok (> x 0)) ok)` → correct bool result
- Fixpoint: safe — g3's own contracts don't use let bindings, so bytecode is unchanged
- All 264 cached proofs must still hold

## Bump

Patch — additive capability, no breaking changes.
