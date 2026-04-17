# Spec: Expand Z3 Translation Coverage

**Date:** 2026-04-14
**Repo:** AIRL
**Priority:** Medium
**Status:** Ready for implementation
**Depends on:** z3-match-binding-fix

---

## Context

The Z3 translator currently handles integer/boolean/float arithmetic and
comparisons. It cannot translate:
- String operations (no Z3 string sort used)
- List operations (`length`, `at`, `append`, etc.)
- Map operations (`map-size`, `map-has`, etc.)
- User-defined function calls
- Lambda expressions

This limits Z3 verification to ~2% of functions. The biggest bang-for-buck
expansions are:

1. **`length` on lists/strings** — used in 24 ensures clauses in stdlib alone
2. **`map-size` / `map-has`** — used in 8 ensures clauses
3. **Inline expansion of simple user functions** in contracts

## Design

### Phase 1: Z3 String Sort + length/string-length

Z3 has a built-in String sort (`Sort::string`). Add:
- `sort_from_type_name("String") -> Some(Sort::string())`
- `translate_int` for `(string-length s)` → `z3::ast::String::length()`
- `translate_bool` for `(string-contains? s sub)` → `z3::ast::String::contains()`
- `translate_string` (new) for string variables and `string-concat`

This unlocks contracts like `(= (string-length result) (+ (string-length a) (string-length b)))`.

### Phase 2: Z3 Sequence Sort for Lists

Z3 has `Seq` (sequence) sort. Add:
- `sort_from_type_name("List") -> Some(Sort::seq(...))`  (parameterized by element type)
- `translate_int` for `(length xs)` → `z3::ast::Seq::length()`
- `translate_bool` for `(list-contains? xs x)` → `z3::ast::Seq::contains()`
- `translate_seq` (new) for `append`, `concat`, `take`, `drop`

This unlocks the 24 `(= (length result) ...)` ensures clauses in stdlib/prelude.

### Phase 3: Uninterpreted Functions for User Calls

For user-defined function calls in contracts that can't be inlined, declare
them as uninterpreted functions in Z3. This allows Z3 to reason about
*relationships* between calls (e.g., `f(x) = f(x)`) without knowing the
implementation. Won't prove much alone, but combined with axioms from the
function's own contracts, it enables compositional reasoning.

### Out of scope

- Map operations (Z3 array sort is possible but complex — defer)
- Lambda/closure translation
- Variant/struct translation

## Testing

- Per phase: add unit tests in translate.rs for each new sort/operation
- Add `z3_proven` fixtures for string-length and list-length contracts
- Verify no regressions on existing numeric/bool tests
