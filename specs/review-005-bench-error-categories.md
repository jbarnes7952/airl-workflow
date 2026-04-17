# Spec: Add Error Categorization to AIRL-bench

**Date:** 2026-04-14
**Repo:** AIRL_bench
**Priority:** Medium
**Status:** Ready for implementation

---

## Context

BENCHMARK-EXPANSION.md specifies 7 error categories (syntax, type, wrong function, control flow, logic, ownership, contract) but findings only report binary PASS/FAIL. Failed tasks are non-actionable without root cause classification.

## Design

1. On task failure, capture stderr and classify the error into categories defined in BENCHMARK-EXPANSION.md
2. Add error category column to findings tables
3. Add aggregate error breakdown to report summary (e.g., "12 failures: 5 syntax, 4 wrong function, 2 control flow, 1 logic")

## Files

- `benchmark.airl` — capture stderr on failure
- `report.airl` — add error category column and aggregate breakdown

## Testing

- Run benchmark with tasks known to fail, verify error categories are assigned
- Verify aggregate breakdown in report summary
