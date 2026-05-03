# Architecture

## Overview

airl-workflow is a multi-agent development orchestration system. A **Director** session coordinates work across multiple repos by spawning ephemeral **Supervisors**, **Workers**, and **Critics** as Claude Code subagents. All coordination state lives in a central Postgres database (**ATC**) — agents themselves are stateless and can crash or restart without losing progress.

```
Overseer  (optional — fleet monitor, cross-Director escalation triage)
  │
Director  (single Claude Code session per operator)
  │
  ├── Supervisor:repo-a  (subprocess with scoped bearer token)
  │     ├── Worker       (plain subagent — one per issue chunk)
  │     ├── Worker       (plain subagent — parallel)
  │     ├── Test Enforcer (plain subagent — coverage gate)
  │     └── Critic       (plain subagent — adversarial review)
  │
  └── Supervisor:repo-b
        └── ...
```

## Agents

### Director

The user-facing session. Handles:
- Spec intake and issue decomposition
- Dispatching issues to the queue and spawning Supervisors
- Cross-repo dependency routing (Requirement Specs)
- Merge authority for library repos (after downstream regression check)
- Orphan reconciliation when Supervisors crash

One Director per operator session. Max concurrent Supervisors is configurable (default 5).

### Supervisor

A subprocess spawned by the Director for a single repo. Receives a batch of issues and either implements them directly (single-file changes) or spawns parallel Workers. Owns the inner review loop:

1. Spawns Workers in parallel for independent file chunks
2. After all Workers signal completion, spawns a Test Enforcer
3. After TE passes, spawns a Critic for adversarial review
4. Handles trivial Critic findings internally (max 2 fix cycles)
5. Escalates substantive blocks to the Director

Leaf repos: Supervisor merges to main autonomously after Critic approval.
Library repos: Supervisor reports ready; Director merges after regression check.

Supervisors run with a **scoped bearer token** (role=supervisor) minted by the Director, so they can only call the ATC tools their role permits.

### Worker

A plain subagent spawned inside the Supervisor session. Implements exactly one issue chunk:

1. Creates a git worktree
2. Reads the target repo's `CLAUDE.md`
3. Implements the change, runs tests
4. Signals the Supervisor via `SendMessage`
5. Waits — the Supervisor drives the TE and Critic phases

Workers never merge. Multiple Workers may run in parallel for independent files within the same issue.

### Test Enforcer (TE)

Spawned by the Supervisor after all Workers for an issue complete. Reads the diff, identifies new functions, writes missing tests (happy-path + sad-path), compiles, and runs the suite. Either signs off (allowing submission to continue) or sends the issue back to the Worker for implementation fixes.

The TE gate is enforced: submission is blocked until TE has signed off.

### Critic

Spawned by the Supervisor after TE passes. Performs adversarial review of the diff against the repo's `CLAUDE.md`. Classifies findings as:

**Blocking** (must name one category): Correctness, Security, Ethos Violation, Architectural Regression, Breaking Change, Deferred Problem

**Advisory**: suggestions the Worker may choose to act on

Trivial blocking findings are fixed internally (max 2 Supervisor-managed cycles). Substantive ones are escalated to the Director, who presents them to the operator.

### Researcher

A read-only subagent spawned by the Director for ambiguous or cross-repo intake. Reads ECOSYSTEM.md, repo CLAUDE.md files, and existing code to produce an analysis before the Director decomposes the work into issues. Not spawned for clear single-repo tasks.

### Overseer

An optional separate Claude Code session running above the Director fleet. Monitors all Directors, Workers, and Supervisors via `query_tree`. Consolidates escalations so the operator has one place to see what needs attention. Does not dispatch issues, spawn agents, or interact with Gitea.

### Deployer

A sidecar container running on the NAS. Polls the `deploy_requests` queue and carries out ATC infrastructure rebuilds (`docker compose up -d --build`). Automatically triggered when a merge touches `atc/**` or `deploy/**`.

## ATC — Air Traffic Control

ATC is a Postgres-backed MCP daemon running on the NAS. All workflow state lives here — agents interact with it exclusively via `mcp__atc__*` tools, never direct SQL.

### Key tables

| Table | What it tracks |
|---|---|
| `agents` | Every registered agent — role, project, heartbeat, parent identity |
| `issue_queue` | Work items: queued → assigned → completed/cancelled |
| `worktrees` | Git worktree lifecycle per Worker |
| `approval_specs` | Worker submissions awaiting TE + Critic sign-off |
| `req_specs` | Cross-repo dependency declarations |
| `blocked_workers` | Workers waiting on a req_spec to resolve |
| `escalations` | Blocking findings surfaced to the operator |
| `deploy_requests` | Pending/running/completed NAS deploys |
| `audit_log` | Immutable record of every state change |

### Liveness

Agents use a **join/leave** model: every agent calls its `register_*` tool on startup and `unregister_*` on clean exit. Unregistering fires an `agent_completed` event to the parent and revokes the agent's ephemeral tokens.

ATC runs two background tasks:
- **`heartbeat_monitor`** (every 30s) — marks agents whose `heartbeat_at` is stale as `silent`. Agents that call `mcp__atc__heartbeat` will flip back to `active`.
- **`gc_agents`** (every hour) — hard-deletes `idle` rows older than 24h and `silent` rows older than 4h (configurable via `ATC_GC_TTL` and `ATC_GC_SILENT_TTL`).

The `silent` state means "hasn't heartbeated recently" — typical for agents doing long builds. The Director detects `idle`/`silent` Supervisors with stale queue rows and reconciles them (see [Operations — Orphan Recovery](operations.md#orphan-recovery)).

### Bearer tokens

Each role gets a scoped token that ATC enforces:
- `director` — can dispatch issues, merge, spawn Supervisors
- `supervisor` — can claim issues, submit work, create worktrees, register/unregister workers
- `worker` — can register itself, create/update worktrees (uses the Supervisor's token)
- `deployer` — can only claim and complete deploy requests

The Director mints short-lived child tokens for Supervisors (default 4-hour TTL). Workers run as plain subagents inside the Supervisor session and inherit the Supervisor's token.

## State flow

```
User gives Director a spec
  → Director calls dispatch_issue  →  issue_queue: queued
  → Director spawns Supervisor     →  agents: supervisor row created
  → Supervisor calls claim_issue   →  issue_queue: assigned
  → Worker implements, signals TE  →  worktrees: active
  → TE passes, Critic approves     →  approval_specs: approved
  → Supervisor merges (leaf) or
    Director merges (library)      →  issue_queue: completed
                                   →  worktrees: merged
```

## Worktree isolation

Every Worker gets its own git worktree at `.worktrees/worker:{project}:{instance}/issue-{id}` inside the target repo. Workers never commit to main directly — merges are always squash-merged by the Supervisor or Director after Critic approval. Worktrees are cleaned up after merge.

## Cross-repo dependencies

When a Worker identifies a change needed in another repo, it opens a **Requirement Spec** via `mcp__atc__open_mr`. The spec routes through the Critic (for approval), then the Director dispatches it to the target repo's Supervisor. The originating Worker is marked `blocked` until the dependency resolves.

Cross-repo changes always route through the Director — Supervisors never talk to each other laterally.
