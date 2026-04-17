# Spec: g3 Z3 Uninterpreted Function Translation

**Date:** 2026-04-15
**Repo:** AIRL
**Priority:** Medium (feature parity — enables congruence reasoning)
**Status:** Ready for implementation
**Depends on:** None (builds on existing z3_bridge_g3.airl)

---

## Context

When a contract references a user-defined function that the Z3 translator doesn't recognize as a builtin, the Rust compiler declares it as a Z3 **uninterpreted function** via `apply_uninterpreted_fn()` (translate.rs:1291-1365). This allows Z3 to reason about the function using the congruence axiom: if `f(a) = f(b)` when `a = b`, without knowing `f`'s implementation.

Example:

```airl
(defn is-valid :sig [(x : Int) -> Bool] :body (and (> x 0) (< x 100)))

(defn process
  :sig [(x : Int) -> Int]
  :requires [(is-valid x)]
  :ensures [(is-valid result)]    ;; Z3 can reason about this
  :body (+ x 1))
```

The Rust translator:
1. Encounters `is-valid` as an unknown operator
2. Creates a Z3 `FuncDecl` with name "is-valid", domain `[Int]`, range `Bool`
3. Caches the `FuncDecl` so repeated calls reuse the same declaration (critical for congruence)
4. Applies the function via `Z3_mk_app(ctx, func_decl, num_args, args[])`

Z3 can then prove `(= (is-valid x) (is-valid x))` (reflexivity) and reason about function relationships in contracts, even without knowing the implementation.

The g3 Z3 bridge's `z3-translate-ast-op` returns 0 for unknown operators (line 500), causing all contracts with user-defined function calls to fall back to "unknown".

## Design

### Part A: New Z3 C Wrappers

The Z3 C API for uninterpreted functions requires:
- `Z3_mk_func_decl(ctx, name_symbol, arity, domain_sorts[], range_sort)` — creates a function declaration
- `Z3_mk_app(ctx, func_decl, num_args, args[])` — applies the function to arguments

Both take arrays, which the g3 bridge cannot pass directly. Use the arity-specialized wrapper approach (same as quantifiers):

Add to `z3.rs`:
- `airl_z3_mk_func_decl1(ctx, name_str, domain_sort, range_sort)` — 1-arg uninterpreted function. Internally constructs the 1-element domain array and calls `Z3_mk_func_decl`.
- `airl_z3_mk_func_decl2(ctx, name_str, domain_sort1, domain_sort2, range_sort)` — 2-arg variant.
- `airl_z3_mk_app1(ctx, func_decl, arg)` — apply 1-arg function.
- `airl_z3_mk_app2(ctx, func_decl, arg1, arg2)` — apply 2-arg function.

Register all four in `pipeline.rs` and `bytecode_marshal.rs`.

1- and 2-arg functions cover the vast majority of contract usage. Functions with 3+ args in contracts are extremely rare — add `_3` variants later if needed.

### Part B: FuncDecl Cache

The Rust translator caches `FuncDecl` by function name to ensure Z3 sees the same declaration for all calls to the same function (required for congruence reasoning). g3 needs the same:

```airl
;; Thread a func-decl-cache through the translator
;; Cache is a list of (name func-decl) pairs
;; On unknown operator:
;;   1. Look up name in cache
;;   2. If found: reuse existing func-decl
;;   3. If not found:
;;      a. Determine arity from argument count
;;      b. Determine range sort from context (Int for z3-translate-int-expr, Bool for z3-translate-bool-expr, etc.)
;;      c. Create func-decl via airl_z3_mk_func_decl1/2
;;      d. Add to cache
;;      e. Apply via airl_z3_mk_app1/2
```

The cache must be threaded through all `z3-translate-*` functions alongside `param-map`. Since g3 doesn't have mutable state, pass and return the updated cache.

### Part C: Range Sort Inference

The Rust translator infers range sort from the calling context:
- Called from `translate_int` → range is `Int`
- Called from `translate_bool` → range is `Bool`
- Called from `translate_real` → range is `Real`
- Called from `translate_string` → range is `String`

g3's translator is dynamically typed, so pass the expected range sort as a parameter:

```airl
;; In z3-translate-ast-op, when operator is unknown:
;; (z3-apply-uninterpreted ctx op-name args param-map func-cache
;;    expected-sort int-sort bool-sort)
```

The `expected-sort` is determined by the parent expression context. For top-level ensures, it's `Bool` (the contract must evaluate to a boolean).

### Part D: Domain Sort Inference

For each argument, infer its Z3 sort:
- If the arg translates successfully as Int → domain sort is Int
- If as Bool → domain sort is Bool
- Default to Int (matching Rust's default in `apply_uninterpreted_fn`)

In practice, domain sorts are almost always Int (AIRL functions primarily operate on integers and lists). The default-to-Int approach matches Rust and avoids complex sort inference.

## Files

- `crates/airl-rt/src/z3.rs` — 4 new extern-c wrappers (`airl_z3_mk_func_decl1`, `airl_z3_mk_func_decl2`, `airl_z3_mk_app1`, `airl_z3_mk_app2`)
- `crates/airl-driver/src/pipeline.rs` — 4 new `register_extern_c` calls
- `crates/airl-runtime/src/bytecode_marshal.rs` — 4 new `register_extern_c` calls
- `bootstrap/z3_bridge_g3.airl` — fallback in `z3-translate-ast-op` for unknown operators, FuncDecl cache threading

## Testing

- AIRL test: contract calling `(is-valid x)` where is-valid is user-defined → g3 uses uninterpreted fn, doesn't return "unknown"
- AIRL test: reflexivity — `:ensures [(= (f x) (f x))]` → proven via congruence
- AIRL test: congruence — `:requires [(= a b)] :ensures [(= (f a) (f b))]` → proven
- AIRL test: non-congruent — `:ensures [(= (f a) (f b))]` without `(= a b)` → unknown (cannot prove)
- AIRL test: 2-arg function — `(g x y)` in contract → func_decl2 + app2 path
- AIRL test: cached decl — same function name called twice in one contract → same FuncDecl reused
- Fixpoint: safe — g3's own contracts don't call user-defined functions, so bytecode is unchanged
- All 264 cached proofs must still hold

## Bump

Patch — additive capability, no breaking changes.
