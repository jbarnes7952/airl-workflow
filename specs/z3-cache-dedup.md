# Spec: DiskCache in check_source + Deduplicate Z3 in run_source_with_z3_info

**Date:** 2026-04-14
**Repo:** AIRL
**Priority:** Medium
**Status:** Ready for implementation

---

## Context

Two efficiency issues in the Z3 pipeline:

1. `check_source` (the `airl check` path) runs Z3 from scratch every time.
   It does not load or save the DiskCache. For iterative development with
   `airl check`, this means redundant Z3 work on every invocation.

2. `run_source_with_z3_info` (used by the test harness for `;;Z3-PROVEN:`
   fixture checks) runs Z3 on all functions to collect verified names, then
   calls `run_source_with_mode` which runs Z3 again. Double work. It also
   ignores VerifyLevel — always verifies all functions regardless of module
   verify level.

## Design

### Part 1: DiskCache in check_source

Add DiskCache load/save to `check_source`, mirroring the pattern in
`run_source_with_mode`:
- Load `.airl-z3-cache` before the verification loop
- Check cache before calling `z3_prover.verify_function`
- Insert results on cache miss
- Evict stale + write at end

If the shared `z3_verify_tops` helper from the AOT spec is implemented first,
`check_source` should just call that helper.

### Part 2: Deduplicate run_source_with_z3_info

Refactor `run_source_with_z3_info` to:
1. Call `z3_verify_tops` (shared helper) which returns `ProofCache`
2. Extract the list of fully-verified function names from the `ProofCache`
3. Pass the same `ProofCache` to `run_source_with_mode` (or inline its
   remaining steps) so Z3 doesn't run twice

This also makes `run_source_with_z3_info` respect VerifyLevel and use DiskCache.

## Testing

- Verify `airl check` on a file with contracts uses the disk cache
  (run twice, second time should be faster / show cache hits)
- Verify `;;Z3-PROVEN:` fixture tests still pass after the refactor
