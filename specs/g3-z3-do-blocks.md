# Spec: g3 Z3 Do Block Translation

**Date:** 2026-04-15
**Repo:** AIRL
**Priority:** Low (feature parity, edge case)
**Status:** Ready for implementation
**Depends on:** None (builds on existing z3_bridge_g3.airl)

---

## Context

The Rust Z3 translator handles `do` blocks in contracts by evaluating to the last expression in the block. The `ExprKind::Do` case appears in all four sort translators:

- `translate_int` (line 388-390): `exprs.last()` → `translate_int(last)`
- `translate_bool` (line 519-521): `exprs.last()` → `translate_bool(last)`
- `translate_real` (line 649-651): `exprs.last()` → `translate_real(last)`
- `translate_string` (line 720-722): `exprs.last()` → `translate_string(last)`

Each is identical: extract the last expression from the block, translate it, ignore all preceding expressions (they're side-effect-only, and Z3 is pure).

Example contract using a do block:

```airl
:ensures [(do
            (assert (> x 0))      ;; side effect, ignored by Z3
            (> result (* x 2)))]  ;; this is the translated expression
```

The g3 Z3 bridge's `z3-translate-ast-expr` has no `ASTDo` case — it falls through to the default branch and returns 0, causing "unknown".

## Design

Add a single case to `z3-translate-ast-expr` for `ASTDo`:

```airl
;; ASTDo has a body which is a list of expressions
;; Z3 translation: translate only the last expression
;; All preceding expressions are side-effects (assertions, prints, etc.)
;; which have no Z3 representation
;;
;; (ASTDo body-list)
;; → (z3-translate-ast-expr ctx (last body-list) param-map int-sort bool-sort)
```

This is approximately 5 lines of code. The `last` function already exists in the AIRL stdlib.

### Edge Cases

- **Empty do block:** `(do)` — should not appear in contracts. If encountered, return 0 (unknown). The Rust translator panics on empty do blocks (`exprs.last().unwrap()`), so this is consistent.
- **Single-expression do:** `(do expr)` — equivalent to just `expr`. Translate normally.
- **Nested do:** `(do (do expr))` — recursive translation handles this automatically.

## Files

- `bootstrap/z3_bridge_g3.airl` — add `ASTDo` case in `z3-translate-ast-expr` (~5 lines)

No Rust-side changes needed.

## Testing

- AIRL test: `:ensures [(do (> result 0))]` — single-expression do → proven
- AIRL test: `:ensures [(do (assert true) (> result 0))]` — multi-expression, last is translated → proven
- AIRL test: `:ensures [(do (assert true) (< result 0))]` — disproven case
- Fixpoint: safe — g3's own contracts don't use do blocks, so bytecode is unchanged
- All 264 cached proofs must still hold

## Bump

Patch — additive capability, no breaking changes.
