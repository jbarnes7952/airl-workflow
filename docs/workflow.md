# Workflow Reference

End-to-end flow from spec intake to merged code.

## Issue lifecycle

```
queued → assigned → [submitted → approved] → completed
                  ↘ cancelled
```

All transitions are recorded in the `issue_queue` table in ATC. The Director and Supervisors drive the state machine via MCP tools — no manual SQL is ever needed.

---

## Phase 1: Intake

The operator gives the Director a spec — a file path, a pasted description, or a natural-language request.

**Single-repo, clear scope:**
The Director dispatches directly. No Researcher needed.

**Cross-repo or ambiguous:**
The Director spawns a **Researcher** subagent first. The Researcher reads ECOSYSTEM.md, relevant repo `CLAUDE.md` files, and existing code, then returns a structured analysis:
- `PLANS` — decomposes into per-repo issues
- `NEW_REPO` — proposes creating a new repo
- `REJECT` — explains why the request can't or shouldn't be done

The Director reviews the Researcher's output, asks clarifying questions if needed, then proceeds to dispatch.

---

## Phase 2: Dispatch

For each repo involved:

1. `mcp__atc__intake_issue` — records the spec in `artifacts/specs/`
2. `mcp__atc__dispatch_issue` — adds a row to `issue_queue` with status `queued`
3. If a Supervisor slot is free: register Supervisor → mint child token → launch via `scripts/spawn-supervisor.sh`
4. Supervisor calls `mcp__atc__claim_issue` → row moves to `assigned`

Issues are dispatched in priority order (lower number = higher priority, default 50).

---

## Phase 3: Implementation

The Supervisor analyses the issue. Two paths:

**Single file / focused change:**
The Supervisor implements directly — no Worker spawned. After implementation, proceeds to Test Enforcement.

**Multiple independent files:**
The Supervisor spawns **parallel Workers** via `Agent(run_in_background=true)`, one per file chunk. Workers run concurrently and each:
1. Creates a git worktree: `.worktrees/worker:{project}:{instance}/issue-{id}`
2. Reads the repo's `CLAUDE.md`
3. Implements the change
4. Runs the build and test suite
5. Signals the Supervisor: `SendMessage({type: "implementation-complete", ...})`

The Supervisor waits for all Workers to signal before proceeding.

---

## Phase 4: Test Enforcement

After all Workers complete, the Supervisor spawns a **Test Enforcer**:

1. TE gets the diff (`git diff main...HEAD`)
2. Identifies new `defn` blocks introduced by the Workers
3. Checks existing tests for coverage gaps
4. Writes missing tests (happy-path + sad-path) into the test files
5. Compiles and runs the test suite

**TE passes:** Supervisor proceeds to Critic review.

**TE fails:** Supervisor re-spawns the Worker with the TE artifact (failure details). Worker fixes the implementation (not the tests). Loop repeats until TE passes.

---

## Phase 5: Critic Review

The Supervisor spawns the **Critic** with the full diff and repo `CLAUDE.md`.

The Critic applies adversarial analysis and returns a structured verdict:

```
## Blocking Findings
1. [Correctness]: The resize handler fires on every keypress, not only on SIGWINCH.
   File: src/pane.airl:147

## Advisory Findings
1. The error message at line 203 could be more descriptive.

## Summary
BLOCK
```

**APPROVE / APPROVE WITH ADVISORY:** Supervisor proceeds to submission.

**BLOCK — trivial fix (max 2 cycles):**
Supervisor re-spawns the Worker with the Critic's fix-request artifact. Worker fixes only the flagged issues. No new TE cycle (TE already signed off). Supervisor re-submits to Critic.

**BLOCK — substantive / after 2 cycles:**
Supervisor escalates to Director. Director presents the escalation to the operator with full context and options: re-scope, cancel, or re-assign.

---

## Phase 6: Submission

After Critic approval:

```
mcp__atc__submit(worker_id, issue_ref, summary, test_results, bump_type)
```

This creates a row in `approval_specs` and records `fixpoint_verified` status (required for library repos).

---

## Phase 7: Merge

**Leaf repos (merge_authority: leaf in ECOSYSTEM.md):**
The Supervisor squash-merges the worktree branch to main, runs tests, and reports `completed` to the Director. The Director bumps the version.

**Library repos (merge_authority: director):**
The Supervisor reports `ready_to_merge`. The Director runs a downstream regression check (builds and tests dependent repos against the proposed change). If clean, Director merges. If broken, Director escalates to operator.

After merge, the worktree branch is deleted and the queue row is closed as `completed`.

---

## Cross-repo dependency flow

When a Worker identifies a change needed in another repo:

1. Worker calls `mcp__atc__open_mr` — creates a `req_specs` row and writes a spec to `artifacts/req-specs/`
2. Critic reviews the req_spec (separate blocking categories: Unjustified, Poorly Scoped, Duplicate, Ethos Violation)
3. If approved, Director dispatches the req_spec as an issue to the target repo's Supervisor
4. Originating Worker is marked `blocked` in `blocked_workers`
5. When the target Supervisor completes and merges, Director sends an unblock signal
6. Originating Worker resumes

---

## Requirement Spec blocking categories

| Category | Meaning |
|---|---|
| Unjustified | The change is solvable within the requesting repo — no cross-repo dependency needed |
| Poorly Scoped | Too vague for a Worker to act on |
| Duplicate | Already covered by an existing issue or req-spec |
| Ethos Violation | Conflicts with AIRL design principles |

---

## Version bumps

Workers determine the semver bump type when signalling completion:
- `patch` — bug fix, docs, minor correction
- `minor` — new feature, non-breaking enhancement
- `major` — breaking interface change (requires operator approval before dispatch)

The Director calls `mcp__atc__bump_version` after merge. Major bumps are never done automatically.

---

## Cascade deploys

After merging changes to `atc/**` or `deploy/**`, `merge_approved` automatically queues a deploy request for the affected containers. The Deployer sidecar picks this up within seconds and rebuilds. No manual SSH or `docker compose` needed.
