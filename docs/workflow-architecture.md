# AIRL Multi-Agent Workflow Architecture

**Last updated:** 2026-04-15
**Version:** airl-workflow 0.1.9
**Codebase:** ~8,100 lines across 57 scripts, 13 hooks, 4 libraries, 8 agent definitions, 1 web dashboard

---

## 1. Overview

The AIRL multi-agent workflow is an orchestration system that coordinates multiple Claude Code AI agent instances to develop, review, test, and merge code across a 15-repo programming language ecosystem. It replaces a single-agent coding assistant with a structured team of specialized agents, each with defined roles, communication boundaries, and quality gates.

The system is built on three primitives:
- **SQLite** (WAL mode) for persistent state — issue queue, agent registry, worktrees, approvals, escalations, audit log
- **Shell scripts** (~57) for all state transitions — every DB mutation goes through a script that validates preconditions and logs to the audit trail
- **Claude Code's Agent/Team API** for spawning, messaging, and shutting down agent instances

A human operator submits requirement specs. The system decomposes them into issues, assigns them to agents, enforces code review, runs test suites, verifies compiler fixpoint, and merges to main — with the operator intervening only on escalations or ambiguous requirements.

---

## 2. Agent Hierarchy

```
Director (1 per machine — top-level orchestrator)
  │
  ├── Researcher (spawned on-demand — read-only ecosystem analysis)
  │
  └── Supervisor (1 per repo — team member, can spawn subagents)
        │
        ├── Worker (plain subagent — implements code in a git worktree)
        ├── Worker (parallel — independent files get parallel Workers)
        ├── Test Enforcer (subagent — writes/runs tests before submission)
        └── Critic (subagent — adversarial code review gate)
```

### Hierarchy Rules
- **Director** is always a team lead. Never implements code directly.
- **Supervisors** are team members (spawned via `Agent` with `team_name`). They can spawn their own subagents (Workers, Critics, Test Enforcers). One Supervisor per project at a time.
- **Workers** are plain subagents of a Supervisor. They work in isolated git worktrees and never merge to main.
- **Test Enforcers** are plain subagents that sit between Worker completion and Critic review.
- **Critics** are adversarial reviewers. They communicate only with the Supervisor — never with Workers or the operator.
- **Researchers** are spawned only when scope is cross-repo or ambiguous. Read-only — they never write code.

### Agent Identity Convention
```
role:project:user:instance
```
Examples: `director:workflow:jbarnes:01`, `supervisor-airl-133`, `worker:airl:jbarnes:x86_64:01`

---

## 3. Agent Roles in Detail

### 3.1 Director (`agents/director.md`)

The top-level orchestrator. Runs as the primary Claude Code session the operator interacts with.

**Responsibilities:**
- Receive requirement specs from the operator
- Decide whether to spawn a Researcher (cross-repo/ambiguous) or dispatch directly (clear single-repo)
- Intake specs → create issues → dispatch to Supervisors
- Process Supervisor reports: merge (library repos), record (leaf repos)
- Handle escalations — present to operator with context and options
- Manage cross-repo dependencies via Requirement Specs
- Run fixpoint verification after every AIRL merge
- Version bump after successful merges
- Auto-pickup queued issues when slots are free

**Startup protocol:**
```bash
bash scripts/register-director.sh director:workflow:${AIRL_USER}:01
export DIRECTOR_ID="director:workflow:${AIRL_USER}:01"
export DIRECTOR_TAG=$(bash -c 'echo $PPID')
```

**Never does:** Implement code, approve without Critic review, communicate laterally between Supervisors.

### 3.2 Researcher (`agents/researcher.md`)

Read-only analyst spawned when the Director can't determine which repos a requirement affects.

**Responsibilities:**
- Read requirement text and analyze the entire ecosystem
- Determine which repos need changes (with per-repo plans)
- Propose new repos if needed
- Reject infeasible requirements with reasoning

**Output:** A research artifact at `artifacts/research/RESEARCH-*.md` containing per-repo plans, dependency ordering, and outcome classification (`PLANS`, `NEW_REPO`, or `REJECT`).

**Communication:** Director only. Never talks to Supervisors, Workers, or the operator.

### 3.3 Supervisor (`agents/supervisor.md`)

Repo-level lead. Manages the full implement→test→review→commit cycle for one project.

**Responsibilities:**
- For single-task issues: implement the change directly (no Worker spawn)
- For multi-file issues: decompose into independent chunks and spawn parallel Workers
- Run build and test suites
- Spawn Test Enforcer for test coverage verification
- Spawn Critic for adversarial review
- Apply fix cycles if Critic finds issues
- Commit to worktree branch (library repos) or merge to main (leaf repos)
- Report results to Director

**Rule:** 1 Supervisor + 1 Worker is banned. Either the Supervisor does the work itself OR it spawns 2+ parallel Workers.

### 3.4 Worker (`agents/worker.md`)

Implements assigned issues in an isolated git worktree.

**Responsibilities:**
- Read the spec and CLAUDE.md for the target repo
- Create a git worktree and branch
- Implement the change
- Run tests
- Submit via `submit.sh`

**Constraints:**
- Never merges to main — only the Director (library repos) or Supervisor (leaf repos) does
- Works in isolation — no lateral communication with other Workers
- One active Worker per project at a time

### 3.5 Test Enforcer (`agents/test-enforcer.md`)

Test coverage gate between Worker completion and Critic review.

**Responsibilities:**
- Analyze the diff to find new/changed functions
- Write missing tests (minimum: 1 happy-path + 1 sad-path per function)
- Run the test suite
- Sign off (`te-signoff.sh`) or reject (`te-reject.sh`)

**System enforcement:** `pre-submit-te-gate.sh` hook blocks `submit.sh` until the Test Enforcer has signed off.

### 3.6 Critic (`agents/critic.md`)

Adversarial but constructive reviewer.

**Responsibilities:**
- Analyze every submission — both code changes and Requirement Specs
- Classify findings as **Blocking** or **Advisory**
- Name the specific category for every Blocking finding

**Code Change Blocking Categories:** Correctness, Security, Ethos Violation, Architectural Regression, Breaking Change, Deferred Problem.

**Requirement Spec Blocking Categories:** Unjustified, Poorly Scoped, Duplicate, Ethos Violation.

**Communication:** Only with the Supervisor (via the Approver role). Never with Workers or the operator.

---

## 4. Issue Lifecycle

```
Operator submits requirement
  │
  ▼
Director: intake.sh → creates spec artifact + issue(s) in issue_queue (status: queued)
  │
  ▼
Director: dispatch.sh → assigns issue to a worker identity (status: assigned)
  │                      creates worktree entry, verifies g3 compiler
  ▼
Director: spawns Supervisor (Agent with team_name)
  │        register-supervisor.sh → agents table (status: active)
  ▼
Supervisor: creates git worktree, implements change
  │         (may spawn parallel Workers for independent chunks)
  ▼
Test Enforcer: writes/runs tests → te-signoff.sh or te-reject.sh
  │
  ▼
Supervisor: submit.sh → creates submission artifact (status: submitted)
  │
  ▼
Supervisor: spawns Critic → review.sh → review artifact
  │
  ▼
Supervisor: approve.sh → creates approval spec artifact
  │
  ▼
Director receives Supervisor report:
  ├── Leaf repo: Supervisor already merged → Director runs merge.sh, version-bump.sh
  └── Library repo: Supervisor committed to branch → Director squash-merges to main
       │
       ▼
       Director: fixpoint-verify.sh (AIRL only — mandatory)
       Director: version-bump.sh → bumps semver, pushes git tag
       Director: unregister-supervisor.sh, cleanup worktree, kill tmux pane
```

### Issue States
```
queued → assigned → completed
                  → cancelled
```

### Worktree States
```
active → submitted → merged
                   → abandoned
```

---

## 5. Database Schema

**Database:** `db/workflow.db` (SQLite, WAL mode, busy_timeout=5000ms)

### 18 Tables

| Table | Purpose | Key Fields |
|-------|---------|------------|
| `agents` | Agent registry — identity, role, status, parent link | `identity, role, status, parent_identity` |
| `issue_queue` | Work items — priority queue with assignment tracking | `issue_ref, project, status, assigned_to, priority, arch_constraint` |
| `worktrees` | Git worktree lifecycle tracking | `name, repo, issue_ref, worker_id, status` |
| `approval_specs` | Approved submissions ready for merge | `spec_id, project, worker_id, issue_ref, critic_status, merge_status` |
| `escalations` | Blocked submissions escalated to operator | `report_id, reason, critic_category, resolution_status` |
| `req_specs` | Cross-repo dependency requests | `spec_id, source_repo, target_repo, status` |
| `blocked_workers` | Workers waiting on cross-repo dependencies | `worker_id, req_spec_id, resolved` |
| `audit_log` | All state transitions for traceability | `actor, action, target, detail` |
| `project_versions` | Current semver per project | `project, major, minor, patch` |
| `version_history` | Version bump history | `project, from_version, to_version, bump_type` |
| `compiler_checks` | g3 compiler compliance records | `worker_id, project, verified` |
| `fixpoint_checks` | AIRL fixpoint verification records | `issue_ref, status, binary_hash` |
| `test_enforcement` | Test Enforcer sign-off/reject records | `worker_id, issue_ref, status` |
| `gh_issues` | GitHub issue intake pipeline | `gh_issue_number, workflow_stage, project` |
| `ci_failures` | GitHub Actions CI failure tracking | `repo, run_id, conclusion` |
| `id_sequences` | Atomic ID generation (replaces file-based) | `sequence_name, next_value` |
| `schema_migrations` | Applied migration tracking | `version, applied_at` |
| `sqlite_sequence` | SQLite internal autoincrement | — |

### WAL Mode
The database uses Write-Ahead Logging for concurrent access. Multiple readers (dashboard, hooks, query scripts) operate simultaneously with one writer. `busy_timeout=5000` prevents "database is locked" errors under contention.

---

## 6. Scripts Reference

### 6.1 Core Workflow Scripts (scripts/)

| Script | Purpose | Called By |
|--------|---------|-----------|
| `init-db.sh` | Initialize or reset the workflow SQLite database | Manual setup |
| `intake.sh` | Intake a requirement spec → create spec artifact + issues in queue | Director |
| `dispatch.sh` | Assign a queued issue to a worker → create worktree entry | Director |
| `submit.sh` | Worker submits completed work → creates submission artifact | Supervisor/Worker |
| `review.sh` | Record Critic review results for a submission | Supervisor |
| `approve.sh` | Issue an Approval Spec → forward to merge pipeline | Supervisor |
| `merge.sh` | Process an Approval Spec → squash merge, test, clean up, version bump | Director |
| `fix-request.sh` | Send a Fix Request back to Worker for trivial issues | Supervisor |
| `escalate.sh` | Escalate a blocked submission to the Director/operator | Supervisor |
| `resolve-escalation.sh` | Resolve an open escalation | Director/Slack bot |
| `version-bump.sh` | Bump semver after successful merge → pushes git tag | Director (via merge.sh) |
| `revert.sh` | Revert a failed merge on a project's main branch | Director |
| `cascade.sh` | DAG-ordered cascading rebuild/retest of all downstream repos | Director |

### 6.2 Agent Lifecycle Scripts

| Script | Purpose | Called By |
|--------|---------|-----------|
| `register-director.sh` | Register Director as active in agents table + run recovery | Director startup |
| `unregister-director.sh` | Mark Director as idle | Director shutdown |
| `register-supervisor.sh` | Register Supervisor in agents table with parent link | Director (after Agent spawn) |
| `unregister-supervisor.sh` | Mark Supervisor as idle | Director (after shutdown_approved) |
| `register-worker.sh` | Register Worker in agents table | Supervisor (after Worker spawn) |
| `unregister-worker.sh` | Mark Worker as idle | Supervisor |
| `register-researcher.sh` | Register Researcher in agents table | Director / post-agent-spawn.sh hook |
| `unregister-researcher.sh` | Mark Researcher as idle | post-research-unregister.sh hook |
| `register-test-enforcer.sh` | Register Test Enforcer in agents table | Supervisor / post-agent-spawn.sh hook |
| `unregister-test-enforcer.sh` | Mark Test Enforcer as idle | post-te-unregister.sh hook |

### 6.3 Query and Diagnostic Scripts

| Script | Purpose | Called By |
|--------|---------|-----------|
| `query.sh` | Query workflow state (active-workers, issue-queue, worktrees, blocked, escalations, stats) | Director, any agent |
| `auto-pickup.sh` | Atomically claim next queued issue (action, not diagnostic) | Director |
| `health-check.sh` | Reconcile DB state vs disk — fix orphaned entries | SessionStart hook |
| `recover.sh` | Requeue orphaned assignments, abandon stale worktrees on director startup | register-director.sh |
| `check-stale.sh` | Detect stale Workers and worktrees | Director |
| `worktree-audit.sh` | Audit unmerged worktrees across all repos | Manual |
| `check-g3-staleness.sh` | Check if g3 binary is stale relative to AIRL runtime | dispatch.sh |
| `queue-watchdog.sh` | Inspect queue and emit routing decisions | Director |

### 6.4 AIRL-Specific Scripts

| Script | Purpose | Called By |
|--------|---------|-----------|
| `fixpoint-verify.sh` | Run three-stage build + fixpoint test, record result | Director (after every AIRL merge) |
| `verify-g3.sh` | Verify g3 compiler is available, record compliance check | dispatch.sh |
| `update-api-manifest.sh` | Regenerate api-manifest.json after AIRL merge | merge.sh |
| `validate-deps.sh` | Validate ecosystem-deps.json for cycles and missing repos | Manual |
| `regression-check.sh` | Post-merge regression check (wrapper around cascade.sh) | Director |

### 6.5 Cross-Repo Dependency Scripts

| Script | Purpose | Called By |
|--------|---------|-----------|
| `req-spec.sh` | Worker creates a Requirement Spec for a change needed in another repo | Worker/Supervisor |
| `approve-req-spec.sh` | Approve a Requirement Spec and forward for dispatch | Director |
| `unblock.sh` | Unblock Workers when their pending Requirement Spec resolves | Director |

### 6.6 GitHub Integration Scripts

| Script | Purpose | Called By |
|--------|---------|-----------|
| `gh-poll.sh` | Poll all ecosystem GitHub repos for new issues and approval comments | gh-poll-loop.sh |
| `gh-poll-loop.sh` | Background poller for GitHub issue intake (runs in SessionStart) | SessionStart hook |
| `gh-triage.sh` | Accept or reject a GitHub issue from the intake queue | Director |
| `gh-gen-plan.sh` | AI-generate a high-level plan for a triaged GH issue | Director |
| `gh-gen-spec.sh` | AI-generate a detailed implementation spec for a GH issue | Director |
| `gh-approve.sh` | Advance a GH issue through the approval pipeline | Director |
| `gh-close.sh` | Post merge commit SHA and close the linked GH issue | merge.sh |
| `gh-sanitize.sh` | Strip prompt injection patterns from user-submitted GH issue text | gh-poll.sh |
| `gh-ci-toggle.sh` | Enable or disable GitHub Actions CI across the ecosystem | Manual |
| `ci-watch.sh` | Poll GitHub Actions for CI failures and dispatch fix issues | Background (deferred) |

### 6.7 Infrastructure Scripts

| Script | Purpose | Called By |
|--------|---------|-----------|
| `backup-db.sh` | Create a hot backup of the workflow SQLite database | register-director.sh |
| `restore-db.sh` | Restore workflow DB from a backup | Manual (emergency) |
| `director-poll.sh` | Background poller for idle directors (multi-machine) | Manual |
| `audit-log.sh` | Record an entry in the audit log | Various scripts |
| `research.sh` | Store a Researcher's output as a durable artifact | Researcher |
| `relayout.sh` | Reformat tmux layout | Manual |

### 6.8 Test Enforcement Scripts

| Script | Purpose | Called By |
|--------|---------|-----------|
| `te-signoff.sh` | Test Enforcer records PASSED decision | Test Enforcer |
| `te-reject.sh` | Test Enforcer records SENT-BACK decision with failure details | Test Enforcer |

---

## 7. Hooks

Hooks are Claude Code lifecycle events that fire shell commands automatically. Configured in `.claude/settings.local.json`.

### 7.1 SessionStart Hooks

| Hook | Trigger | Purpose |
|------|---------|---------|
| `health-check.sh` | Session begins | Reconcile DB state — fix orphaned agents, stale worktrees |
| `cleanup-agent-panes.sh` | Session begins | Kill stale tmux panes from prior sessions (compares panes vs active agents in DB) |
| `DIRECTOR_TAG computation` | Session begins | Set `DIRECTOR_TAG=$PPID` for team name uniqueness |
| `gh-poll-loop.sh` | Session begins (async) | Start background GitHub issue intake poller |

### 7.2 UserPromptSubmit Hooks

| Hook | Trigger | Purpose |
|------|---------|---------|
| `pre-task-researcher-gate.sh` | Before processing each user message | Inject routing reminder: Researcher for cross-repo, direct dispatch for single-repo |

### 7.3 PreToolUse Hooks (fire before Bash commands)

| Hook | Trigger | Purpose |
|------|---------|---------|
| `pre-commit-fixpoint.sh` | Before any `git commit` on AIRL repo | Block commit unless fixpoint is verified — prevents merging without fixpoint |
| `pre-submit-te-gate.sh` | Before any `submit.sh` call | Block submission unless Test Enforcer has signed off |

### 7.4 PostToolUse Hooks (fire after Bash commands)

| Hook | Trigger | Purpose |
|------|---------|---------|
| `post-agent-spawn.sh` | After any `Agent` tool call | Auto-register supervisors/researchers/TEs in workflow DB |
| `post-issue-complete.sh` | After any Bash that marks an issue completed | Send Slack notification |
| `post-research-unregister.sh` | After `research.sh` completes | Auto-unregister the Researcher agent |
| `post-te-unregister.sh` | After `te-signoff.sh` or `te-reject.sh` | Auto-unregister the Test Enforcer |
| `post-version-bump-check.sh` | After `version-bump.sh` | Canary: warn if AIRL release tag wasn't pushed |
| `post-dispatch.sh` | After `dispatch.sh` | Send Slack notification |
| `post-intake.sh` | After `intake.sh` | Send Slack notification |

---

## 8. Libraries (scripts/lib/)

| Library | Purpose |
|---------|---------|
| `user.sh` | Resolve `AIRL_USER` (defaults to Unix username). Sourced by all scripts. Provides `db_exec` and `db_query` wrappers that inject `PRAGMA busy_timeout=5000` on every SQLite connection. |
| `slack-notify.sh` | Slack notification bridge — fire-and-forget HTTP POST to localhost bot. Never fails the calling script. |
| `ci-repos.sh` | List of GitHub repos watched for CI failure detection. Format: `PROJECT:gh-owner/repo-name`. |
| `gh-repos.sh` | List of all AIRL ecosystem GitHub repos for issue intake. Format: `PROJECT:gh-org/repo-name`. |

---

## 9. Web Dashboard

A real-time dashboard at `http://localhost:7654` showing workflow state.

| File | Purpose |
|------|---------|
| `web/server.py` | Python HTTP server — serves `/api/data` (JSON from SQLite) and static files. Reads all major tables + git status for each repo. |
| `web/index.html` | Single-page dashboard — agent status, issue queue, worktrees, approvals, escalations, version history. Auto-refreshes. |
| `web/start.sh` | Launcher script |
| `web/slack_bot.py` | Slack bot — receives webhook events, posts to channels, handles button interactions (resolve escalation) |
| `web/slack_bot_start.sh` | Slack bot launcher |

---

## 10. Artifact System

All workflow outputs are persisted as markdown files in `artifacts/` (gitignored):

| Directory | Contents | Created By |
|-----------|----------|------------|
| `artifacts/specs/` | Intake spec artifacts (`SPEC-*.md`) | `intake.sh` |
| `artifacts/submissions/` | Worker submission artifacts (`SUB-*.md`) | `submit.sh` |
| `artifacts/reviews/` | Critic review artifacts (`SUB-*-review.md`) | `review.sh` |
| `artifacts/approvals/` | Approval spec artifacts (`APPROVE-*.md`) | `approve.sh` |
| `artifacts/escalations/` | Escalation report artifacts | `escalate.sh` |
| `artifacts/research/` | Researcher output artifacts (`RESEARCH-*.md`) | `research.sh` |
| `artifacts/req-specs/` | Requirement Spec artifacts | `req-spec.sh` |

---

## 11. Quality Gates

The workflow enforces several mandatory gates that cannot be bypassed:

### 11.1 Fixpoint Verification (AIRL only)
After every AIRL merge, the g3 bootstrap compiler must compile itself to a bitwise-identical binary. Three enforcement points:
1. `merge.sh` checks the `fixpoint_checks` table — blocks merge if not verified
2. `pre-commit-fixpoint.sh` hook blocks `git commit` on AIRL main without fixpoint
3. Git `pre-push` hook blocks push without fixpoint

### 11.2 Test Enforcement
`pre-submit-te-gate.sh` blocks `submit.sh` unless the `test_enforcement` table has a `passed` record for the worker+issue combination.

### 11.3 Critic Review
`approve.sh` requires a critic_status of `approved` or `approved_with_advisory`. No path to merge without Critic analysis.

### 11.4 g3 Compiler Verification
`dispatch.sh` checks that the g3 binary exists and is not stale before dispatching non-AIRL ecosystem issues. All ecosystem repos (except AIRL itself and AIRLOS) compile with g3, not rustc.

---

## 12. Cross-Repo Dependency Protocol

When a Supervisor discovers it needs a change in another repo:

```
Supervisor: req-spec.sh → creates Requirement Spec artifact
  → Supervisor blocked, sends escalation to Director
    → Director: approve-req-spec.sh (if valid)
      → Director: dispatch.sh for target repo
        → Target Supervisor implements the dependency
          → Director: unblock.sh → original Supervisor resumes
```

Cross-repo dependencies **always route through the Director**. Supervisors never communicate laterally.

---

## 13. Multi-Machine / Multi-Arch Support

The workflow supports running on multiple machines (e.g., x86_64 + arm64):

- **`arch_constraint`** on `issue_queue` pins issues to specific architectures
- **`auto-pickup.sh`** only claims issues matching the local arch (or unconstrained issues)
- **`director-poll.sh`** runs as a background loop on idle machines, claiming queued work
- **Cross-arch verify jobs** — after an AIRL merge on one arch, verify jobs are dispatched for other arches

### Concurrent Director Safety
- `DIRECTOR_TAG=$PPID` ensures unique team names per Director session
- Team names are `hostname-DIRECTOR_TAG-suffix` (e.g., `the-cube-3614410-z3-parity`)
- SQLite WAL mode handles concurrent reads from multiple Director processes

---

## 14. Project Registry

The workflow manages 15 repos in the AIRL ecosystem:

| Repo | Language | Purpose | Merge Authority |
|------|----------|---------|----------------|
| AIRL | Rust + AIRL | Core language compiler + runtime | Library |
| CairLI | AIRL | CLI framework | Library |
| airline | AIRL | Async framework | Library |
| AIRL_castle | AIRL | Kafka SDK | Library |
| airl_kafka_cli | AIRL | Kafka CLI client | Leaf |
| AirTraffic | AIRL | MCP server framework | Library |
| AirLog | AIRL | Structured logging | Library |
| AIReqL | AIRL | HTTP client library | Library |
| airtools | AIRL | Static analysis linter + LSP | Leaf |
| AIRLchart | AIRL | Code visualization (Graphviz DOT) | Leaf |
| AIRL_bench | AIRL | Code generation benchmark harness | Leaf |
| kafka_sdk_bench | AIRL + Python | Kafka SDK benchmark | Leaf |
| AIRLOS | C + asm | Capability-based microkernel | Leaf |
| canopy | AIRL | Algebraic TUI framework | Library |
| AirMux | AIRL + C | Terminal multiplexer | Leaf |

**Merge authority:**
- **Library:** Supervisor commits to worktree branch → Director squash-merges to main after cascade verification
- **Leaf:** Supervisor merges directly to main → Director records the merge

---

## 15. Current State (as of 2026-04-15)

- **AIRL version:** 0.20.2
- **Issues processed:** 136 (100 in queue table)
- **Agents registered:** 41
- **Approval specs:** 8
- **Worktrees tracked:** 49
- **Version bumps recorded:** 34
- **Audit log entries:** 179
- **Active work:** Issues 133-136 (g3 Z3 feature parity — Real/String sorts, quantifiers, match translation, strict verify mode)
