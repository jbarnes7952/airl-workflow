# Spec: Wire Z3 Verification into AOT Compilation Path

**Date:** 2026-04-14
**Repo:** AIRL
**Priority:** Critical
**Status:** Ready for implementation

---

## Context

The Z3 contract verification pipeline runs during `run_source_with_mode` (the
bytecode interpreter path), but the AOT compilation path — `compile_to_object`
and `compile_to_object_with_imports` — skips Z3 entirely. These are the
functions called by `airl run` (AOT mode) and `airl compile`.

This means every compiled AIRL binary has never been Z3-verified through the
compilation that produced it. Disproven contracts are not caught. VerifyLevel
is not enforced. Proven-clause opcode elision does not happen. Trusted-fn
contract skipping does not happen. The binary still has runtime assertion
opcodes (all of them, unelided), but static verification is absent.

This is the single most impactful gap in the contract system.

## Design

### What to change

Add Z3 verification to both `compile_to_object` and
`compile_to_object_with_imports` in `pipeline.rs`. The implementation should
mirror the existing pattern in `run_source_with_mode` (lines 182-295):

1. After parsing and type-checking user source, before bytecode compilation:
   - Create `Z3Prover`, `ProofCache`, `trusted_fns`, `DiskCache`
   - For each `Defn` in user tops, dispatch on `verify_level_for_fn`
   - Trusted → `trusted_fns.insert()`
   - Proven → Z3 verify, hard error on Disproven/Unknown/TranslationError
   - Checked → Z3 verify, hard error on Disproven, warn on Unknown/TranslationError
   - Populate `ProofCache` and `DiskCache`
2. Pass `proof_cache.into_proven_set()` and `trusted_fns` to the bytecode compiler
3. Save DiskCache at the end

### Scope clarification

- Stdlib source is compiled via `compile_source_to_bytecode` which is a
  separate helper. Stdlib contracts can be Z3-verified in a follow-up; for
  this spec, only user source needs the Z3 pass.
- `run_file_with_preloads` also skips Z3 — fix it in this same spec since
  the pattern is identical.

### Extract shared Z3 helper

To avoid copy-pasting the Z3 loop a third time, extract a helper:

```rust
fn z3_verify_tops(
    tops: &[TopLevel],
    mode: PipelineMode,  // or just a flag for check-only vs. compile
) -> Result<(ProofCache, HashSet<String>), PipelineError>
```

This replaces the inline Z3 loops in `run_source_with_mode`, `check_source`,
`run_file_with_preloads`, and the two `compile_to_object` functions.

## Testing

- Add an AOT fixture test that compiles a function with a disproven contract
  via `compile_to_object` and asserts it returns `PipelineError::ContractDisproven`
- Add an AOT fixture test with a proven contract and verify the emitted opcodes
  do NOT include `AssertEnsures` for the proven clause (opcode elision works)
- Run the existing `z3_proven_basic.airl` through the AOT path
