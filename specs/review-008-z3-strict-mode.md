# Spec: Enforce Z3 Disproven Contracts in Strict Mode

**Date:** 2026-04-14
**Repo:** AIRL
**Priority:** Medium
**Depends on:** z3-proven-adoption (issue-125 stdlib annotations)
**Status:** Ready for implementation

---

## Context

When Z3 finds a counterexample (Disproven), the driver prints a warning to stderr but continues execution. The `:verify Proven` module-level annotations are parsed but the enforcement behavior is incomplete — Disproven results in Proven mode should be hard compile errors, not warnings.

## Design

1. In `pipeline.rs` z3_verify_tops(): when VerifyLevel is Proven and Z3 returns Disproven, emit a hard compile error (not warning)
2. Default behavior (`:verify Checked`) remains as warnings — honestly documented and fine
3. Add `--strict` CLI flag as alternative to module-level `:verify Proven`
4. Update CLAUDE.md known issue #4 when complete

## Files

- `crates/airl-driver/src/pipeline.rs` — z3_verify_tops enforcement logic
- `crates/airl-solver/` — ensure Disproven results propagate correctly

## Testing

- Fixture: function with provably broken contract in `:verify Proven` module → must fail compilation
- Fixture: same function in `:verify Checked` → must warn but succeed
- Existing verify_level fixtures should continue passing
