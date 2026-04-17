# Spec: Add Execution Timeout to AIRL-bench

**Date:** 2026-04-14
**Repo:** AIRL_bench
**Priority:** Medium
**Status:** Ready for implementation

---

## Context

No execution timeout exists. A generated program that loops infinitely will hang the benchmark run. Standard practice is 5-60 seconds per task.

## Design

1. Add a configurable timeout (default 30 seconds) for each task execution (both AIRL and Python)
2. Tasks that exceed the timeout should be marked FAIL with error category "timeout"
3. Report timeout count separately in findings

## Files

- `runner.airl` — add timeout to shell-exec calls

## Testing

- Create a test task with an infinite loop, verify it times out and is marked FAIL
- Verify timeout count appears in findings
