# Spec: Implement Prompt Ablation in AIRL-bench

**Date:** 2026-04-14
**Repo:** AIRL_bench
**Priority:** Medium
**Status:** Ready for implementation

---

## Context

Benchmark runs change multiple variables simultaneously (guide version, few-shot examples, AIRL version, task count). Cannot isolate which factor caused improvement.

## Design

1. Define a standard ablation matrix: (no guide, condensed only, full guide, full guide + few-shot) × (fixed model, fixed AIRL version, fixed task set)
2. Run each cell of the matrix with multi-run variance (depends on SPEC-004)
3. Report a contribution table showing isolated effect of each variable

## Dependencies

- SPEC-004 (multi-run variance) should be implemented first

## Files

- `benchmark.airl` — ablation matrix runner

## Testing

- Run ablation matrix with at least 2x2 cells, verify contribution table is generated
