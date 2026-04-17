# Spec: g3 Z3 Real/String Sort Translation

**Date:** 2026-04-15
**Repo:** AIRL
**Priority:** Medium (feature parity)
**Status:** Ready for implementation
**Depends on:** None (builds on existing z3_bridge_g3.airl)

---

## Context

The Rust compiler's Z3 translator (`crates/airl-solver/src/translate.rs`) handles four sorts: Int, Bool, Real, String. The g3 compiler's Z3 bridge (`bootstrap/z3_bridge_g3.airl`) only handles Int and Bool. This means contracts over float or string values fall back to runtime checking in g3 even when the Rust compiler can prove them statically.

The Z3 C API functions for Real and String sorts need to be:
1. Wrapped in `crates/airl-rt/src/z3.rs` (Rust extern-c wrappers)
2. Registered in `crates/airl-driver/src/pipeline.rs` (AOT builtin map)
3. Called from `bootstrap/z3_bridge_g3.airl` (AIRL-side translator)

## Design

### Part A: Real Sort

Add to `z3.rs`:
- `airl_z3_mk_real_sort(ctx)` — wraps `Z3_mk_real_sort`
- `airl_z3_mk_real(ctx, num, den)` — wraps `Z3_mk_real(ctx, num_i32, den_i32)`
- `airl_z3_mk_int2real(ctx, ast)` — wraps `Z3_mk_int2real` (for int literals in real context)

Register all three in `pipeline.rs` and `bytecode_marshal.rs`.

In `z3_bridge_g3.airl`, extend `z3-sort-for-type`:
```
"Float" → (airl_z3_mk_real_sort ctx)
"F64"   → (airl_z3_mk_real_sort ctx)
```

Add `z3-translate-real-expr` handling:
- Float literals: scale by 1,000,000, pass as `(airl_z3_mk_real ctx scaled 1000000)` — matches Rust's 6-decimal precision approach
- Int literals in real context: `(airl_z3_mk_int2real ctx (airl_z3_mk_int_val ctx val int-sort))`
- Arithmetic: reuse existing `airl_z3_mk_add2/sub2/mul2/div` (Z3 Real sort accepts these)
- Comparisons: reuse existing `airl_z3_mk_lt/le/gt/ge/eq`
- If/ITE: reuse existing `airl_z3_mk_ite`

Special cases (matching Rust translator):
- NaN → return "unknown" (cannot represent)
- Infinity → return "unknown" (cannot represent)

### Part B: String Sort

Add to `z3.rs`:
- `airl_z3_mk_string_sort(ctx)` — wraps `Z3_mk_string_sort`
- `airl_z3_mk_string_val(ctx, str)` — wraps `Z3_mk_string(ctx, cstr)`
- `airl_z3_mk_seq_length(ctx, ast)` — wraps `Z3_mk_seq_length` (for `string-length`)
- `airl_z3_mk_seq_contains(ctx, a, b)` — wraps `Z3_mk_seq_contains` (for `string-contains?`)
- `airl_z3_mk_seq_concat2(ctx, a, b)` — wraps `Z3_mk_seq_concat` (for `str` / `string-concat`)

Register all five in `pipeline.rs` and `bytecode_marshal.rs`.

In `z3_bridge_g3.airl`, extend `z3-sort-for-type`:
```
"String" → (airl_z3_mk_string_sort ctx)
```

Add `z3-translate-string-expr` for string variable references and `str` calls.
Extend `z3-translate-op` to handle `string-length` → `airl_z3_mk_seq_length` (returns Int sort, usable in Int comparisons).

## Files

- `crates/airl-rt/src/z3.rs` — 8 new extern-c wrappers
- `crates/airl-driver/src/pipeline.rs` — 8 new `register_extern_c` calls
- `crates/airl-runtime/src/bytecode_marshal.rs` — 8 new `register_extern_c` calls
- `bootstrap/z3_bridge_g3.airl` — extend sort map, add real/string translation paths
- `scripts/build-g3.sh` — no change needed (already links `-lz3`)

## Testing

- Rust unit tests in `z3.rs` for each new wrapper (null safety, type casting)
- AIRL test: function with `:requires [(> x 0.0)]` float contract → g3 Z3 returns "proven" or "disproven"
- AIRL test: function with `:ensures [(> (string-length result) 0)]` → g3 Z3 verifies
- Fixpoint must pass (g3's own contracts don't use float/string sorts, so bytecode is unchanged)

## Bump

Patch — additive capability, no breaking changes.
