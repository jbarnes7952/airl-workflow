# airl-workflow — Project Instructions

## Overview

Multi-agent workflow orchestration for the AIRL project ecosystem. Five Claude Code team roles (Supervisor, Worker, Approver, Critic, Merger) coordinate development across 5 repos using SQLite state and shell scripts.

**Source spec:** `~/Downloads/airl_multiagent_spec_v0.4.docx`
**Design spec:** `~/repos/AIRL/docs/superpowers/specs/2026-03-29-multiagent-workflow-design.md`

## Project Registry

**See `~/repos/AIRL/ECOSYSTEM.md` for the complete, authoritative project list.** Do not maintain a copy here — read ECOSYSTEM.md at dispatch time to get current repos, versions, and dependencies.

## Quick Reference

All workflow operations use ATC MCP tools. See `agents/director-v2.md` for
the complete v1→v2 tool mapping.

## Architecture

- **State:** PostgreSQL via ATC MCP server (192.168.0.135:8765)
- **Agents:** AGENTS.md definitions in `agents/` — one per role
- **Scripts:** Workflow operations in `scripts/` — v2-era launchers and utilities (spawn-supervisor.sh, gh-*.sh, etc.)
- **Templates:** Canonical document formats in `templates/`
- **Artifacts:** Generated specs/reports in `artifacts/` (gitignored)

## Director Startup

At the start of every Director session, run the v2 startup protocol:
1. `mcp__atc__health_check`
2. `mcp__atc__register_director`
3. `mcp__atc__register_with_overseer`
4. `TeamCreate(team_name: "${AIRL_HOST}-${DIRECTOR_TAG}")`
5. `CronCreate` for heartbeat

See `agents/director-v2.md` for full details.

## Conventions

- Agent identities follow `role:project:user:instance` format (e.g., `director:workflow:tbarnes:01`, `worker:cairli:01`)
- Worktree names follow `worker:{project}:{instance}/issue-{id}` format
- All scripts validate preconditions before modifying state
- repos/AIRL is prioritized in the dispatch queue (priority 10 vs default 50)
- Only repos/AIRL may invoke `cargo` or the bootstrap build. All other repos use `g3` exclusively.

## Constraints

- The Critic communicates only with the Approver — never with other roles
- The Merger only acts on valid Approval Specs — no informal merges
- One Supervisor active per project at a time — enforced by register-supervisor.sh
- Supervisors spawn parallel Workers for independent files/issues — this is the primary reason Workers exist
- Each Worker gets its own worktree and branch; multiple Workers may operate on the same project simultaneously if they touch independent files
- Workers never merge to main — only the Merger does
