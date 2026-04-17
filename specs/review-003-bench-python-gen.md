# Spec: Fix Python Generation in AIRL-bench

**Date:** 2026-04-14
**Repo:** AIRL_bench
**Priority:** High
**Status:** Ready for implementation

---

## Context

Runs 022 and 023 (the flagship 100% results) show 0 tokens, 0ms, and all FAIL for Python across every task. The Python comparison pipeline is broken or silently disabled, making token efficiency and correctness comparisons invalid. The README's "122 vs 283" completion token comparison cannot be reproduced from any current benchmark run.

## Design

1. Diagnose why Python generation produces 0 tokens and 0 ms in recent runs
2. Fix the Python pipeline so `--with-python` produces valid results
3. Re-run the 100-task benchmark with working Python generation
4. Update findings with the corrected comparison data

## Files

- `benchmark.airl` — benchmark orchestrator
- `runner.airl` — task execution pipeline

## Testing

- Run benchmark with `--with-python` flag, verify non-zero tokens and times for Python
- Verify PASS/FAIL results for Python tasks are meaningful
