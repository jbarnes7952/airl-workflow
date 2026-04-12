# airl-workflow — Project Instructions

## Overview

Multi-agent workflow orchestration for the AIRL project ecosystem. Five Claude Code team roles (Supervisor, Worker, Approver, Critic, Merger) coordinate development across 5 repos using SQLite state and shell scripts.

**Source spec:** `~/Downloads/airl_multiagent_spec_v0.4.docx`
**Design spec:** `~/repos/AIRL/docs/superpowers/specs/2026-03-29-multiagent-workflow-design.md`

## Project Registry

| Repo | Language | Purpose |
|------|----------|---------|
| `repos/AIRL` | Rust + AIRL | Core language; produces g3 compiler |
| `repos/CairLI` | AIRL | CLI framework |
| `repos/airline` | AIRL | Async framework |
| `repos/AIRL_castle` | AIRL | Kafka SDK |
| `repos/airl_kafka_cli` | AIRL | Kafka CLI client |
| `repos/AirTraffic` | AIRL | MCP server framework |
| `repos/AirLog` | AIRL | Structured logging framework |
| `repos/AIRLOS` | C + asm | Capability-based microkernel |
| `repos/airshell` | AIRL | Interactive shell for AIRLOS |
| `repos/AirLock` | AIRL | SSH client for AIRLOS |
| `repos/canopy` | AIRL | Algebraic TUI framework |
| `repos/AirMux` | AIRL + C | Terminal multiplexer (tmux-like, Canopy-based) |

## Quick Reference

```bash
# Initialize/reset database
bash scripts/init-db.sh

# Dispatch an issue to a Worker
bash scripts/dispatch.sh <project> <issue-ref> <title> [priority]

# Worker submits completed work
bash scripts/submit.sh <worker-id> <issue-ref> <summary> <test-results>

# Merger squash-merges a worktree
bash scripts/merge.sh <approval-spec-id>

# Query workflow state
bash scripts/query.sh <command> [args...]
```

## Architecture

- **State:** SQLite database at `db/workflow.db` (schema in `db/schema.sql`)
- **Agents:** AGENTS.md definitions in `agents/` — one per role
- **Scripts:** Workflow operations in `scripts/` — thin wrappers around sqlite3 + file generation
- **Templates:** Canonical document formats in `templates/`
- **Artifacts:** Generated specs/reports in `artifacts/` (gitignored)

## Director Startup

At the start of every Director session, register before doing any other work:

```bash
bash scripts/register-director.sh director:workflow:${AIRL_USER}:01
export DIRECTOR_ID="director:workflow:${AIRL_USER}:01"
```

At session end: `bash scripts/unregister-director.sh $DIRECTOR_ID`

## Conventions

- Agent identities follow `role:project:user:instance` format (e.g., `director:workflow:tbarnes:01`, `worker:cairli:01`)
- Worktree names follow `worker:{project}:{instance}/issue-{id}` format
- All scripts validate preconditions before modifying state
- repos/AIRL is prioritized in the dispatch queue (priority 10 vs default 50)
- Only repos/AIRL may invoke `cargo` or the bootstrap build. All other repos use `g3` exclusively.

## Constraints

- The Critic communicates only with the Approver — never with other roles
- The Merger only acts on valid Approval Specs — no informal merges
- One Worker active per project at a time
- Workers never merge to main — only the Merger does
