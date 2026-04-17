# Spec: Remove or Correct Performance Table in README

**Date:** 2026-04-14
**Repo:** AIRL
**Priority:** Critical
**Status:** Ready for implementation

---

## Context

The performance table in README.md claims "42x faster than Python" for fib(35) at 56ms and "41x faster" for fact(20) at 6ms. These numbers were projected from an unboxed AOT optimization plan (`2026-03-24-unboxed-aot.md`), written into the README before any benchmark was run (commit `aa5a1bd`), and left unchanged after the optimization was disabled (commit `a8b73df`). The unboxed path is hardcoded off at `bytecode_aot.rs:1330` (`let is_eligible = false`). Actual measured performance on the current boxed AOT path shows Python 20-23x faster.

## Design

1. Remove the current performance table entirely from README.md (lines 247-250)
2. Remove the "42x faster than Python" bullet in the Project Stats section (line 341)
3. Replace with honest statement: "Current AOT uses boxed value representation. Unboxed native integer compilation is designed but disabled pending a calling convention fix. Performance benchmarks will be published when the unboxed path ships."
4. If a performance section is desired, use measured numbers from the current boxed AOT path

## Testing

- Visual review of README.md
- Verify no stale performance claims remain via grep
