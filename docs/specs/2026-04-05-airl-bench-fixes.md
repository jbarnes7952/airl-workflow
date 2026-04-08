# Spec: AIRL_bench Methodology Fixes

**Repo:** `repos/AIRL_bench`
**Bump type:** minor

## Problems

1. `--airl-only` flag silently drops Python — runs used for comparison lack a baseline
2. Summary conflates prompt tokens (guide-inflated) with completion tokens (actual code size)
3. One test case per task — a function hardcoding the expected output passes
4. All 100 tasks are simple algorithmic problems; Python scores 96–100% trivially
5. No AIRL-specific task categories (async, Result pipelines, contracts)

## Changes

### 1. `benchmark.airl` — warn on `--airl-only` in comparison context

When `--airl-only` is set and no `--no-compare` flag is given, print a prominent warning:

```
WARNING: --airl-only set. No Python baseline will be collected.
         Token comparisons will be invalid. Use --no-compare to suppress this warning.
```

Add `--no-compare` flag that suppresses the warning for intentional single-language runs.

### 2. `report.airl` — fix summary token section

Currently the summary "Token Usage" table shows prompt tokens (dominated by the LLM
guide, not comparable). Change to:

```markdown
### Token Usage (completion tokens — generated code only)

|                        | AIRL | Python |
|------------------------|------|--------|
| Total completion tokens | N   | N      |
| Avg per task            | N   | N      |
| Ratio (AIRL/Python)     | N.NN |       |

### Prompt tokens (context cost — for reference only)

|                        | AIRL   | Python |
|------------------------|--------|--------|
| Avg per task            | N      | N      |
| Note: AIRL includes ~13k token LLM guide | | |
```

Pull these from the already-collected `airl-completion-tok` / `py-completion-tok`
and `airl-prompt-tok` / `py-prompt-tok` fields.

### 3. `tasks/` — add multi-test-case support

Change task file format to support multiple test cases with a separator:

```markdown
Write a function called `safe-divide` ...

---TESTS---
safe-divide(10, 3) => 3
safe-divide(10, 0) => error
safe-divide(0, 5) => 0
safe-divide(-6, 2) => -3
```

Update `runner.airl` to parse `---TESTS---` section and run each assertion.
A task passes only if ALL test cases pass. Update `compare-outputs` accordingly.

For backward compatibility: tasks without `---TESTS---` use current behavior.

### 4. `tasks/` — add 10 AIRL-strength tasks

New task files `30_async_race.md` through `39_contract_violation.md`:

| File | Task | Why it favors AIRL |
|------|------|--------------------|
| `30_async_race.md` | Fetch two values concurrently, return first | airline reactor |
| `31_result_chain.md` | Parse → validate → transform, propagate errors | Result combinators |
| `32_state_machine.md` | 4-state connection FSM, 6 transitions | match + immutable state |
| `33_error_collect.md` | Validate 5 fields, collect ALL errors (not first) | Result List |
| `34_pipeline_compose.md` | Compose 4 transforms, each can fail | and-then chaining |
| `35_retry_logic.md` | Retry with backoff, return Ok or Err after N | Result + recursion |
| `36_event_aggregate.md` | Aggregate stream of events by key | fold + map |
| `37_validated_record.md` | Constructor that enforces invariants via :requires | contracts |
| `38_option_chain.md` | Chain 4 operations that may return nil | ok-or + and-then |
| `39_contract_violation.md` | Write :requires/:ensures that catch a real bug | AIRL-only |

Tasks 37–39 are AIRL-only by nature (Python has no direct equivalent).
For those, omit Python comparison and note why in the report.

### 5. `benchmark.airl` — add `--runs N` flag

Run each task N times (default 1 for backward compat). Report pass rate `X/N`
instead of PASS/FAIL when N > 1. Useful for measuring model non-determinism.

## Files to Modify

| File | Change |
|------|--------|
| `benchmark.airl` | `--no-compare` flag, `--runs N` flag, warning on `--airl-only` |
| `report.airl` | Fix token summary, add completion/prompt split, pass rate support |
| `runner.airl` | Multi-test-case parsing and execution |
| `tasks/01_safe_divide.md` ... | Add `---TESTS---` sections to existing tasks |
| `tasks/30_async_race.md` ... `39_contract_violation.md` | New task files |

## Bump Type: minor
