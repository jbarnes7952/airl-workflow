# Spec: Adopt Proven VerifyLevel on Stdlib Functions with Verifiable Contracts

**Date:** 2026-04-14
**Repo:** AIRL
**Priority:** Low (after z3-aot-path and z3-translation-expansion)
**Depends on:** z3-aot-path, z3-test-coverage
**Status:** Ready for implementation

---

## Context

The VerifyLevel system (Trusted/Proven/Checked) was added in issue-112, but
no code in the codebase uses `Proven` or `Trusted`. All functions default to
`Checked`, which means Unknown/TranslationError produces a warning and falls
back to runtime checking.

The stdlib has ~83 ensures clauses with purely numeric/boolean contracts that
Z3 can verify (e.g., `(>= result 0)`, `(<= result 4294967295)`, range bounds).
These are candidates for `Proven` verification — if Z3 can't prove them, that
should be a compilation error, not a silent fallback.

## Design

### Phase 1: Identify and tag provable stdlib modules

Audit each stdlib module. For modules where ALL functions have Z3-verifiable
contracts (numeric/bool only, no function calls Z3 can't translate):

1. Wrap the module in `(module :verify Proven ...)`
2. Run `airl check` — if any function produces Unknown/TranslationError,
   either fix the contract or keep that function at `Checked`

Candidates:
- `stdlib/sha256.airl` — all contracts are `(>= result 0)` / `(<= result N)` bounds
- `stdlib/math.airl` — numeric bounds and comparisons

### Phase 2: Tag Trusted for bootstrap-internal functions

Functions in the bootstrap compiler that are only called internally and have
`(valid x)` contracts provide no static verification value. Wrapping them in
`(module :verify Trusted)` skips Z3 entirely (saving compile time) and skips
runtime assertion opcodes (saving execution time).

This should only be done for modules where:
- All contracts are `(valid x)` / `(valid result)` (no semantic value)
- The module is internal to the bootstrap (not user-facing)

### Phase 3: valid() cleanup in stdlib

For stdlib functions where `(valid x)` is the only contract, consider:
- Replacing with meaningful contracts where possible (e.g., `(>= (length result) 0)`)
- Removing the contract annotation entirely if no meaningful property exists
- Keeping `(valid x)` only where nil-checking is genuinely the contract

This is a large-scale annotation quality pass and should be done incrementally.

## Testing

- For each module tagged `Proven`: `airl check` must pass with no warnings
- For each module tagged `Trusted`: verify no contract opcodes in compiled output
- Run full `cargo test` and g3 fixpoint after each module change
