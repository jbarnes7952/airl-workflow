# TE Report: {TE_ID}

| Field | Value |
|-------|-------|
| te_id | {TE_ID} |
| outcome | {PASSED \| SENT-BACK} |
| te_identity | {te-identity} |
| worker_id | {worker-id} |
| issue_ref | {issue-ref} |
| round | {N} |
| completed_at | {datetime} |

---

## New Functions Identified

<!-- List every new `defn` added in the Worker's diff -->

| Function | File | Has Happy Path? | Has Sad Path? |
|----------|------|----------------|---------------|
| `{fn-name}` | `{file.airl}` | {yes \| no} | {yes \| N/A \| no} |

---

## Tests Written

<!-- One entry per function tested -->

### `{fn-name}`

- **Test file:** `{tests/test-foo.airl}` (created or appended)
- **Happy path:** `{what the test asserts}`
- **Sad path:** `{what the test asserts, or "N/A — no failure conditions"}``

---

## Test Run Output

```
{summary line from ./g3 run, e.g. "Results: 12 passed, 0 failed"}
```

<!-- On failure only: -->
```
{exact failure output from the test binary}
```

---

## Outcome

**{PASSED | SENT-BACK}**

<!-- If PASSED: -->
All new functions have happy + sad path coverage. Test suite passes.
Submission cleared for Critic review.

<!-- If SENT-BACK: -->
### What Worker Must Fix

The following tests written by TE are failing. Worker must fix the **implementation**
(not the tests — TE's tests are correct).

1. `{function-name}` in `{file.airl}`: {exact failure — expected vs actual}
2. ...

Do NOT delete TE's test files. Fix the source so they pass, then signal Supervisor
with `implementation-complete` for a new TE cycle.
