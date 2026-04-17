# Spec: Add Multi-Run Variance Analysis to AIRL-bench

**Date:** 2026-04-14
**Repo:** AIRL_bench
**Priority:** High
**Status:** Ready for implementation

---

## Context

All benchmark results are single runs. LLM output is non-deterministic — single-run claims of "100% pass rate" or "0.43x token ratio" are not statistically defensible. TODO.md lists this as unfinished.

## Design

1. Add a `--runs N` flag (default 3, recommend 5) that repeats each configuration N times
2. Report per-task: mean pass rate, std dev, 95% confidence interval
3. Report aggregate: mean ± CI for pass rate, token ratio, execution time
4. A claim like "100% pass rate" should require 100% on all N runs, or be reported as "100% (3/3 runs)" or "97% ± 3% (5 runs)"
5. Update findings format to include variance data

## Files

- `benchmark.airl` — add --runs flag and iteration logic
- `report.airl` — update report generation with statistical columns

## Testing

- Run benchmark with `--runs 3`, verify per-task and aggregate stats are present
- Verify confidence intervals are computed correctly
