# Spec: g3 Z3 Seq/List Sort Operations

**Date:** 2026-04-15
**Repo:** AIRL
**Priority:** Medium (feature parity — 24 stdlib ensures clauses affected)
**Status:** Ready for implementation
**Depends on:** None (builds on existing z3_bridge_g3.airl)

---

## Context

The Rust Z3 translator models AIRL lists as Z3 `Seq(Int)` sequences. This enables static verification of contracts involving `length` on lists and `list-contains?`:

- `Z3_mk_seq_length` (translate.rs:475) — translates `(length xs)` to a Z3 Int expression
- `Z3_mk_seq_unit` + `Z3_mk_seq_contains` (translate.rs:344) — translates `(list-contains? xs v)` by wrapping `v` in a unit sequence and checking containment

The g3 Z3 bridge already has `airl_z3_mk_seq_length` (for `string-length`) and `airl_z3_mk_seq_contains` (for `string-contains?`), but these operate on Z3 String sort. Lists need the `Seq(Int)` sort, which g3 has no way to construct. The `z3-sort-for-type` function has no case for `"List"`.

This means any contract like `:ensures [(= (length result) n)]` on a list-returning function falls back to runtime checking in g3, even though the Rust compiler proves it statically. 24 stdlib ensures clauses use this pattern.

## Design

### Part A: New Z3 C Wrappers

Add to `z3.rs`:
- `airl_z3_mk_seq_sort(ctx, elem_sort)` — wraps `Z3_mk_seq_sort(ctx, elem_sort)`. Creates `Seq(Int)` when passed int-sort, `Seq(Bool)` for bool-sort, etc.
- `airl_z3_mk_seq_unit(ctx, elem_ast)` — wraps `Z3_mk_seq_unit(ctx, elem)`. Creates a unit sequence from a single element. Needed for `list-contains?` translation.

Register both in `pipeline.rs` and `bytecode_marshal.rs`.

### Part B: Sort Map Extension

In `z3_bridge_g3.airl`, extend `z3-sort-for-type`:

```airl
"List"    → (airl_z3_mk_seq_sort ctx int-sort)
"ListInt" → (airl_z3_mk_seq_sort ctx int-sort)
```

AIRL lists are homogeneously `Int` at the Z3 level (matching Rust's approach). Real-world AIRL lists are polymorphic but contracts over lists typically involve integer properties (length, element values).

### Part C: Operator Translation

Extend `z3-translate-ast-op` (and `z3-translate-op` if applicable):

**`length` on lists:**
The operator `length` already maps to `airl_z3_mk_seq_length` for strings. For lists, the same Z3 function works — `Z3_mk_seq_length` operates on any `Seq` sort. The key change is ensuring the scrutinee is translated as `Seq(Int)` rather than `String`:

```airl
;; In z3-translate-ast-op, when op is "length":
;; If the argument's type is List (from type context), use seq-sort path
;; The actual Z3 call is the same: (airl_z3_mk_seq_length ctx arg-ast)
```

No new Z3 call needed for `length` — only sort inference.

**`list-contains?` on lists:**
```airl
;; (list-contains? xs val)
;; →
;; (airl_z3_mk_seq_contains ctx
;;   xs-ast                              ;; Seq(Int)
;;   (airl_z3_mk_seq_unit ctx val-ast))  ;; wrap val as unit Seq(Int)
```

This mirrors the Rust translator's approach: the element is wrapped in `Z3_mk_seq_unit` before calling `Z3_mk_seq_contains`, because Z3's seq-contains checks subsequence containment, not element membership directly.

### Part D: List Literal Translation

When a list literal appears in a contract (rare but possible), it needs to be built as a Z3 sequence:
- Empty list: create an empty `Seq(Int)` via `airl_z3_mk_seq_empty` (may need a third wrapper)
- Non-empty: fold `airl_z3_mk_seq_concat2` over `airl_z3_mk_seq_unit` for each element

For v1, return "unknown" for list literals in contracts — focus on `length` and `list-contains?` which are the high-value operations. List literal support can be added later if needed.

## Files

- `crates/airl-rt/src/z3.rs` — 2 new extern-c wrappers (`airl_z3_mk_seq_sort`, `airl_z3_mk_seq_unit`)
- `crates/airl-driver/src/pipeline.rs` — 2 new `register_extern_c` calls
- `crates/airl-runtime/src/bytecode_marshal.rs` — 2 new `register_extern_c` calls
- `bootstrap/z3_bridge_g3.airl` — extend `z3-sort-for-type` for "List", add `list-contains?` to `z3-translate-ast-op`

## Testing

- AIRL test: function with `:ensures [(= (length result) (+ (length xs) 1))]` → g3 Z3 returns "proven"
- AIRL test: function with `:ensures [(list-contains? result x)]` after cons → g3 Z3 returns "proven"
- AIRL test: `(= (length (list)) 0)` → proven (empty list length)
- AIRL test: disproven case — `:ensures [(= (length result) 0)]` when result is non-empty → disproven with counterexample
- Fixpoint: safe — g3's own contracts don't use list operations in contracts, so bytecode is unchanged
- All 264 cached proofs must still hold

## Bump

Patch — additive capability, no breaking changes.
