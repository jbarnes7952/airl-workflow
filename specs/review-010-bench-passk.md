# Spec: Add Pass@K Sampling to AIRL-bench

**Date:** 2026-04-14
**Repo:** AIRL_bench
**Priority:** Low
**Status:** Ready for implementation

---

## Context

Standard LLM code benchmarks (HumanEval, MBPP) report Pass@1 and Pass@K (typically K=10). AIRL-bench generates one sample per task, understating model capability and not distinguishing "model can never solve this" from "model solves this 70% of the time."

## Design

1. Add a `--samples K` flag that generates K independent solutions per task
2. Report Pass@1 (fraction where first sample passes) and Pass@K (fraction where any of K samples passes)
3. Lower priority than multi-run variance (SPEC-004) but standard for publishable LLM benchmarks

## Dependencies

- SPEC-004 (multi-run variance) should be implemented first

## Files

- `benchmark.airl` — add --samples flag and K-sample generation

## Testing

- Run with `--samples 3`, verify Pass@1 and Pass@3 are reported
- Verify Pass@K >= Pass@1 (mathematical invariant)
