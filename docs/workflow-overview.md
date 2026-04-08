# AIRL Multi-Agent Workflow — System Overview

## What It Is

This is a **multi-agent development orchestration system** where five specialized Claude Code agent roles coordinate development across an ecosystem of 6–12 repositories. All state is tracked in a SQLite database, and shell scripts form the operational backbone connecting agents to state transitions.

The system implements a **software factory** pattern: work enters as specs, flows through dispatch → implementation → adversarial review → merge, with formal handoffs and audit trails at every step.

---

## Agent Hierarchy

```
                        ┌──────────────┐
                        │   OPERATOR   │  (human — you)
                        │  (user/you)  │
                        └──────┬───────┘
                               │ specs, decisions, escalation responses
                               ▼
                     ┌───────────────────┐
                     │    DIRECTOR       │  team lead session
                     │ director:wf:01    │  (top-level orchestrator)
                     └─────┬───┬───┬────┘
                           │   │   │      TeamCreate + Agent(team_name)
              ┌────────────┘   │   └────────────┐
              ▼                ▼                 ▼
     ┌────────────────┐ ┌───────────┐  ┌────────────────┐
     │ SUPERVISOR:AIRL│ │ SUPV:CairLI│ │ SUPV:airline   │  ... up to 5
     │ (team member)  │ │(team member)│ │ (team member)  │     in parallel
     └──┬──────┬──────┘ └──┬────┬───┘  └──┬────┬───────┘
        │      │           │    │          │    │
        ▼      ▼           ▼    ▼          ▼    ▼
     Worker  Critic     Worker Critic   Worker  Critic
   (subagent)(subagent) (sub)  (sub)   (sub)   (sub)
```

**Three tiers:**
1. **Director** — the team lead. Receives specs from the operator, decomposes into issues, spawns Supervisors.
2. **Supervisors** — team members (one per repo). Own the full implement→review→fix cycle within their repo. Spawn Workers and Critics as subagents.
3. **Workers/Critics** — subagents of their Supervisor. Workers write code; Critics review it.

> **Why team members vs subagents?** This is a Claude Code constraint. A subagent cannot spawn sub-subagents. But a team member (spawned via `TeamCreate` + `Agent(team_name)`) can spawn its own subagents. So Supervisors must be team members to manage Workers and Critics beneath them.

---

## The Five Agent Roles

```
┌─────────────┐   ┌─────────────┐   ┌─────────────┐   ┌─────────────┐   ┌─────────────┐
│  SUPERVISOR  │   │   WORKER    │   │  APPROVER   │   │   CRITIC    │   │   MERGER    │
│─────────────│   │─────────────│   │─────────────│   │─────────────│   │─────────────│
│ Dispatches   │   │ Implements  │   │ Review gate │   │ Adversarial │   │ Sole write  │
│ issues       │   │ code in     │   │ for all     │   │ reviewer    │   │ access to   │
│ Manages      │   │ worktrees   │   │ submissions │   │ Classifies  │   │ main branch │
│ queue        │   │ Runs tests  │   │ Invokes     │   │ findings as │   │ Squash-     │
│ Handles      │   │ Submits     │   │ Critic      │   │ Blocking or │   │ merges      │
│ escalations  │   │ work        │   │ Routes      │   │ Advisory    │   │ Runs tests  │
│              │   │ Files       │   │ decisions   │   │             │   │ Deletes     │
│              │   │ req-specs   │   │             │   │             │   │ worktrees   │
└─────────────┘   └─────────────┘   └─────────────┘   └─────────────┘   └─────────────┘
```

| Role | Identity | Key Constraint |
|------|----------|----------------|
| **Supervisor** | `supervisor:workflow:01` | Never implements code, never merges |
| **Worker** | `worker:{project}:{nn}` | Only works in assigned repo, never merges to main |
| **Approver** | `approver:workflow:01` | Never writes code, never merges |
| **Critic** | `critic:workflow:01` | Talks **only** to Approver — total isolation |
| **Merger** | `merger:workflow:01` | Only acts on formal Approval Specs — no informal merges |

---

## The Happy Path — End-to-End Issue Flow

```
 OPERATOR                DIRECTOR              SUPERVISOR             WORKER              APPROVER    CRITIC     MERGER
    │                       │                      │                    │                    │          │          │
    │  "Add TLS to airline" │                      │                    │                    │          │          │
    │──────────────────────▶│                      │                    │                    │          │          │
    │                       │                      │                    │                    │          │          │
    │                       │ 1. intake.sh         │                    │                    │          │          │
    │                       │ 2. dispatch.sh       │                    │                    │          │          │
    │                       │ 3. TeamCreate        │                    │                    │          │          │
    │                       │ 4. Agent(team)       │                    │                    │          │          │
    │                       │─────────────────────▶│                    │                    │          │          │
    │                       │                      │                    │                    │          │          │
    │                       │                      │ spawn Worker       │                    │          │          │
    │                       │                      │───────────────────▶│                    │          │          │
    │                       │                      │                    │                    │          │          │
    │                       │                      │                    │ a. git worktree    │          │          │
    │                       │                      │                    │ b. implement code  │          │          │
    │                       │                      │                    │ c. write tests     │          │          │
    │                       │                      │                    │ d. submit.sh ─────▶│          │          │
    │                       │                      │                    │                    │          │          │
    │                       │                      │                    │                    │ review   │          │
    │                       │                      │                    │                    │─────────▶│          │
    │                       │                      │                    │                    │          │          │
    │                       │                      │                    │                    │◀─────────│          │
    │                       │                      │                    │                    │ APPROVE  │          │
    │                       │                      │                    │                    │          │          │
    │                       │                      │                    │                    │ approve.sh         │
    │                       │                      │                    │                    │─────────────────────▶│
    │                       │                      │                    │                    │                     │
    │                       │                      │                    │                    │          │  merge   │
    │                       │                      │                    │                    │          │  squash  │
    │                       │                      │                    │                    │          │  test    │
    │                       │                      │◀─────────────────────────────────────────────────────────────│
    │                       │                      │ "merged, tests pass"                   │          │          │
    │                       │◀─────────────────────│                    │                    │          │          │
    │                       │  report: merged      │                    │                    │          │          │
    │                       │                      │                    │                    │          │          │
    │                       │ version-bump.sh      │                    │                    │          │          │
    │                       │ cascade.sh           │                    │                    │          │          │
    │◀──────────────────────│ "done"               │                    │                    │          │          │
```

---

## The Escalation Path — When the Critic Blocks

```
  WORKER              APPROVER            CRITIC             SUPERVISOR           OPERATOR
    │                    │                   │                    │                    │
    │  submit.sh ───────▶│                   │                    │                    │
    │                    │  review request  ▶│                    │                    │
    │                    │                   │                    │                    │
    │                    │◀── BLOCK:         │                    │                    │
    │                    │    [Correctness]  │                    │                    │
    │                    │                   │                    │                    │
    │                    │                   │                    │                    │
    │                    ├── Is it trivial? ─┤                    │                    │
    │                    │                   │                    │                    │
    │         ┌──────────┴──────────┐        │                    │                    │
    │         │ YES: Fix Request    │        │                    │                    │
    │◀────────│ fix-request.sh      │        │                    │                    │
    │         │ (Worker fixes,      │        │                    │                    │
    │         │  resubmits)         │        │                    │                    │
    │         └─────────────────────┘        │                    │                    │
    │                    │                   │                    │                    │
    │         ┌──────────┴──────────┐        │                    │                    │
    │         │ NO: Escalate        │        │                    │                    │
    │         │ escalate.sh ────────┼────────┼───────────────────▶│                    │
    │         └─────────────────────┘        │                    │                    │
    │                    │                   │                    │ Present to user    │
    │                    │                   │                    │───────────────────▶│
    │                    │                   │                    │                    │
    │                    │                   │                    │  Decision:         │
    │                    │                   │                    │◀───────────────────│
    │                    │                   │                    │  re-scope / cancel │
    │                    │                   │                    │  / re-assign       │
```

---

## Cross-Repo Dependency Flow (Requirement Specs)

```
    Worker:airline                Director               Worker:AIRL
         │                           │                       │
         │ "I need AIRL to           │                       │
         │  export TLS primitives"   │                       │
         │                           │                       │
         │ req-spec.sh ─────────────▶│                       │
         │                           │                       │
         │ status = BLOCKED          │ 1. Review req-spec    │
         │ zzz...                    │ 2. Approve            │
         │                           │ 3. dispatch.sh AIRL   │
         │                           │ 4. Spawn Supervisor   │
         │                           │──────────────────────▶│
         │                           │                       │ implement
         │                           │                       │ test
         │                           │◀──────────────────────│ done
         │                           │                       │
         │                           │ merge.sh              │
         │                           │ unblock.sh            │
         │                           │                       │
         │◀──────────────────────────│                       │
         │ UNBLOCKED — resume work   │                       │
         │                           │                       │
```

> **Cross-repo deps always route through the Director.** Supervisors never talk to each other laterally. This creates a single coordination point that sequences dependency order and avoids deadlocks.

---

## Cascade Regression Testing (DAG-Ordered)

When a library repo merges, `cascade.sh` tests all downstream dependents in topological waves:

```
                          AIRL (trigger — just merged)
                        ┌───┴───┬───────────┬───────────┐
                        ▼       ▼           ▼           ▼
                ┌── Wave 1 (parallel) ──────────────────────┐
                │  CairLI    airline    AIRL_castle  AIReqL │
                └───┬────────┬──────────┬───────────────────┘
                    │        │          │
                    ▼        │          │
                ┌── Wave 2 ──┼──────────┼───────────────────┐
                │  airl_     │    AirTraffic                │
                │  kafka_cli │                              │
                └────────────┴──────────────────────────────┘
                             │
                             ▼
                ┌── Wave 3 ──────────────────────────────────┐
                │  airshell  (depends on airline + CairLI)   │
                └────────────────────────────────────────────┘

    If Wave 1 fails → Wave 2 dependents are BLOCKED → escalation generated
```

The cascade uses **Kahn's algorithm** for topological sorting — it computes in-degrees from `ecosystem-deps.json`, peels off zero-in-degree nodes as parallel waves, and blocks any project whose dependency failed.

---

## SQLite State Machine

The database tracks the lifecycle of every entity:

```
Issue Lifecycle:
  queued ──▶ assigned ──▶ completed
                 │
                 └──▶ cancelled

Worktree Lifecycle:
  active ──▶ submitted ──▶ merged
                  │
                  └──▶ abandoned

Approval Spec Lifecycle:
  pending ──▶ merged
       │
       └──▶ failed

Requirement Spec Lifecycle:
  pending_review ──▶ approved ──▶ dispatched ──▶ completed
        │
        └──▶ rejected

Escalation Lifecycle:
  open ──▶ resolved
    │
    └──▶ cancelled
```

---

## Key Database Tables

```
┌─────────────────┐     ┌─────────────────┐     ┌─────────────────┐
│     agents       │     │   issue_queue    │     │    worktrees     │
│─────────────────│     │─────────────────│     │─────────────────│
│ identity (PK)    │◀────│ assigned_to (FK) │     │ name (PK)        │
│ role             │     │ project          │     │ repo             │
│ project          │     │ issue_ref (UQ)   │◀────│ issue_ref (FK)   │
│ status           │     │ title            │     │ worker_id (FK)──▶│agents│
└─────────────────┘     │ priority         │     │ status           │
                         │ status           │     └─────────────────┘
                         └─────────────────┘              │
                                                          │
┌─────────────────┐     ┌─────────────────┐     ┌────────┴────────┐
│   req_specs      │     │  approval_specs  │     │ blocked_workers  │
│─────────────────│     │─────────────────│     │─────────────────│
│ spec_id (PK)     │     │ spec_id (PK)     │     │ worker_id (FK)   │
│ source_repo      │     │ worker_id (FK)   │     │ req_spec_id (FK) │
│ target_repo      │     │ worktree (FK)    │     │ resolved         │
│ proposed_change  │     │ critic_status    │     └─────────────────┘
│ status           │     │ merge_status     │
└─────────────────┘     └─────────────────┘     ┌─────────────────┐
                                                 │   audit_log      │
┌─────────────────┐     ┌─────────────────┐     │─────────────────│
│  escalations     │     │ project_versions │     │ actor            │
│─────────────────│     │─────────────────│     │ action           │
│ report_id (PK)   │     │ project (PK)     │     │ target           │
│ reason           │     │ major/minor/patch│     │ detail           │
│ resolution_status│     │ updated_by       │     │ logged_at        │
└─────────────────┘     └─────────────────┘     └─────────────────┘
```

---

## Script Map — What Each Script Does

```
                          ┌─────────────────────────────┐
                          │         LIFECYCLE            │
                          ├─────────────────────────────┤
  init-db.sh ────────────▶│ Create/reset SQLite schema   │
  intake.sh ─────────────▶│ Store spec, pre-create issues│
  dispatch.sh ───────────▶│ Assign issue → Worker        │
  submit.sh ─────────────▶│ Worker submits completed work│
  review.sh ─────────────▶│ Record Critic analysis       │
  approve.sh ────────────▶│ Issue Approval Spec          │
  merge.sh ──────────────▶│ Record merge success/failure │
  version-bump.sh ───────▶│ Bump project semver          │
                          └─────────────────────────────┘

                          ┌─────────────────────────────┐
                          │     CROSS-REPO / DEPS        │
                          ├─────────────────────────────┤
  req-spec.sh ───────────▶│ Create Requirement Spec      │
  approve-req-spec.sh ───▶│ Approve a Requirement Spec   │
  unblock.sh ────────────▶│ Unblock a waiting Worker     │
  cascade.sh ────────────▶│ DAG-ordered regression test  │
  validate-deps.sh ──────▶│ Check ecosystem-deps.json    │
                          └─────────────────────────────┘

                          ┌─────────────────────────────┐
                          │     REVIEW / ESCALATION      │
                          ├─────────────────────────────┤
  fix-request.sh ────────▶│ Send fix request to Worker   │
  escalate.sh ───────────▶│ Create Escalation Report     │
  regression-check.sh ───▶│ Check for regressions        │
  verify-g3.sh ──────────▶│ Verify g3 compiler available │
                          └─────────────────────────────┘

                          ┌─────────────────────────────┐
                          │     QUERY / AUDIT            │
                          ├─────────────────────────────┤
  query.sh ──────────────▶│ Inspect workflow state       │
  audit-log.sh ──────────▶│ Record state transitions     │
  check-stale.sh ────────▶│ Find stale worktrees/workers │
  revert.sh ─────────────▶│ Revert a failed merge        │
                          └─────────────────────────────┘
```

---

## Communication Matrix

```
                  Director  Supervisor  Worker  Approver  Critic  Merger  Operator
Director             ─        send       ─       ─         ─       ─      send/recv
Supervisor         recv        ─        send    recv       ─      recv    send(esc)
Worker               ─       recv        ─      send       ─       ─       ─
Approver             ─       send       send      ─       send    send     ─
Critic               ─        ─          ─      send       ─       ─       ─
Merger               ─       send        ─       recv      ─       ─       ─

Key:  send = initiates messages to     recv = receives messages from
      ─ = no direct communication
```

---

## Summary

This workflow implements a **formal software development pipeline** as a multi-agent system:

1. **Intake** — Specs enter, get decomposed into per-repo issues
2. **Dispatch** — Issues are priority-queued and assigned to Workers (AIRL gets priority 10, others 50)
3. **Implementation** — Workers code in isolated git worktrees, using g3 compiler (never cargo, except for AIRL core)
4. **Review** — Every submission gets adversarial Critic review; the Approver routes the decision
5. **Merge** — Only the Merger touches main; post-merge cascade testing validates the ecosystem
6. **Cross-repo** — Requirement Specs formalize inter-repo dependencies, with blocking/unblocking tracked in SQLite
7. **Escalation** — Blocking issues surface to the operator with structured context and decision options
