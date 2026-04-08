# Airtest Ecosystem Adoption Plan

**Goal:** Consistent test infrastructure across all AIRL ecosystem projects using the airtest framework, stdlib/test.airl assertions, and JSON-line output.

## Current State

| Tier | Repos | Files | Status |
|------|-------|-------|--------|
| **Ready now** | AIRL_castle (28), CairLI (7), airl_kafka_cli (3), airline (8), airlhttp (5), AIReqL (4) | 55 | `test-*.airl` naming, need `airtest.sexp` manifests |
| **Minor rename** | airshell (5), airtools (1) | 6 | Uses `test_*.airl` — rename to `test-*.airl` |
| **Config needed** | airlDelivery (9) | 9 | Uses `*-test.airl` — rename to `test-*.airl` |
| **Shell runner** | AirTraffic, AIRLchart | 0 | Need new airtest-compatible test files |
| **Special** | AIRL (67 AOT + 1 stdlib) | 68 | Keep AOT runner, add airtest for stdlib tests |
| **No tests** | AIRL_bench, kafka_sdk_bench | 0 | Benchmarks, not test targets |

## Standardization Rules

### 1. Naming convention
All test files: `tests/test-<name>.airl` (hyphen prefix, not underscore, not suffix)

### 2. Assertion functions
All tests use `stdlib/test.airl` assertions:
```airl
(assert-eq actual expected "label")
(assert-true condition "label")
(assert-ok result "label")
(assert-err result "label")
(assert-contains haystack needle "label")
```

These emit JSON-line protocol (`{"test":"label","status":"pass"}`) to stdout for airtest to collect.

### 3. Manifest
Every testable repo gets an `airtest.sexp`:
```clojure
(airtest
  (project "<project-name>")
  (sources ["src/<main>.airl" ...])
  (tests   "tests/")
  (stdlib  true)
  (g3      "../AIRL/g3"))
```

### 4. Test output
JSON report per airtest spec:
```json
{"version":1,"project":"CairLI","results":[...],"summary":{"total":N,"passed":N,"failed":N}}
```

## Implementation Phases

### Phase 1: Add manifests to ready repos (0 code changes)

Create `airtest.sexp` in each repo that already has `test-*.airl` files:

| Repo | Sources | Tests | Notes |
|------|---------|-------|-------|
| AIRL_castle | `kafka/*.airl` (33 files) | `tests/` (28 files) | Largest test suite |
| CairLI | `src/cairli.airl` | `tests/` (7 files) | |
| airl_kafka_cli | `src/*.airl` + `../CairLI/src/cairli.airl` | `tests/` (3 files) | Cross-repo dep on CairLI |
| airline | `src/*.airl` | `tests/` (8 files) | |
| airlhttp | `*.airl` (root level) | `tests/` (5 files) | Sources not in src/ |
| AIReqL | `src/*.airl` | `tests/` (4 files) | Rename `smoke.airl` → `test-smoke.airl` |

**Verify:** Run `airtest` in each repo and confirm JSON output.

### Phase 2: Rename non-standard test files

| Repo | Current | New | Count |
|------|---------|-----|-------|
| airshell | `test_parser.airl` etc. | `test-parser.airl` etc. | 5 files |
| airtools | `test_runner.airl` | `test-runner.airl` | 1 file |
| airlDelivery | `resolve-test.airl` etc. | `test-resolve.airl` etc. | 9 files |

Add `airtest.sexp` to each after rename.

### Phase 3: Migrate assertions to stdlib/test.airl

Many test files use ad-hoc assertion patterns:
```airl
;; Current (ad-hoc)
(if (= result expected)
  (print "PASS: test name\n")
  (do (print "FAIL: test name\n") (exit 1)))

;; Target (stdlib/test.airl)
(assert-eq result expected "test name")
```

This is the bulk of the work. Per repo:

| Repo | Files to migrate | Effort |
|------|-----------------|--------|
| AIRL_castle | 28 | High — custom debug functions need wrapping |
| CairLI | 7 | Medium — has custom `check` helper |
| airline | 8 | Medium — mix of patterns |
| airlhttp | 5 | Low |
| airl_kafka_cli | 3 | Low |
| AIReqL | 4 | Low |
| airshell | 5 | Low |
| airlDelivery | 9 | Medium — integration tests with shell steps |
| airtools | 1 | Low |

### Phase 4: Write new tests for untested repos

| Repo | What to test | Priority |
|------|-------------|----------|
| AirTraffic | MCP protocol (initialize, tools/list, prompts/list, prompts/get) | Medium — has shell tests to port |
| AIRLchart | DOT output, import following | Low — has shell tests that work |
| mynameisAIRL | Already has shell tests — port to airtest format | Low |

### Phase 5: CI integration

Add `airtest` as a step in the workflow:
- Supervisor runs `airtest` after build, before submitting
- Test results go in the submission artifact
- Critic verifies test coverage

## Execution Plan

Each phase is one dispatch per repo. Phases 1-2 are safe and fast. Phase 3 is the real work.

**Dispatch order (by impact):**

| # | Issue | Repo | Phase | Est. effort |
|---|-------|------|-------|-------------|
| 1 | airtest-manifest | AIRL_castle | 1 | Small — manifest only |
| 2 | airtest-manifest | CairLI | 1 | Small |
| 3 | airtest-manifest | airline | 1 | Small |
| 4 | airtest-manifest | airlhttp | 1 | Small |
| 5 | airtest-manifest | airl_kafka_cli | 1 | Small |
| 6 | airtest-manifest | AIReqL | 1+2 | Small + 1 rename |
| 7 | airtest-rename | airshell | 2 | 5 renames |
| 8 | airtest-rename | airlDelivery | 2 | 9 renames |
| 9 | airtest-rename | airtools | 2 | 1 rename |
| 10 | airtest-migrate | AIRL_castle | 3 | Large — 28 files |
| 11 | airtest-migrate | CairLI | 3 | Medium — 7 files |
| 12 | airtest-migrate | airline | 3 | Medium — 8 files |
| 13+ | ... remaining repos | | 3 | ... |

**Parallelism:** Issues 1-9 (manifests + renames) can all run in parallel — one Supervisor per repo. Issues 10+ (assertion migration) are sequential per repo but parallel across repos.

## What NOT to change

- **AIRL AOT tests** (`tests/aot/`) — keep `run_aot_tests.sh`. These use the EXPECT pattern and are tightly coupled to the AOT compiler. Airtest doesn't replace them.
- **AIRLchart shell tests** — comprehensive DOT validation that doesn't fit the airtest model. Keep as-is.
- **Benchmark repos** (AIRL_bench, kafka_sdk_bench) — not test targets.
