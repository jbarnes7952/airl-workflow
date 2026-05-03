# airl-workflow — Project Instructions

## Overview

Multi-agent workflow orchestration for the AIRL project ecosystem. A Director coordinates development across multiple repos using per-repo Supervisors, ephemeral Workers, and adversarial Critics — all backed by ATC Postgres state via MCP tools.

**Source spec:** `~/Downloads/airl_multiagent_spec_v0.4.docx`
**Design spec:** `~/repos/AIRL/docs/superpowers/specs/2026-03-29-multiagent-workflow-design.md`

## Project Registry

**See `~/repos/AIRL/ECOSYSTEM.md` for the complete, authoritative project list.** Do not maintain a copy here — read ECOSYSTEM.md at dispatch time to get current repos, versions, and dependencies.

## Quick Reference

All workflow operations use ATC MCP tools. See `agents/director-v2.md` for
the complete v1→v2 tool mapping.

## Configuration

All environment-specific values (ATC host/port, Gitea URL, Postgres credentials, paths, model names, timeouts) live in **`config/config.yaml`**. This file is gitignored — copy `config/config.example.yaml` to get started. Shell scripts source `scripts/lib/load-config.sh` which parses it; env vars set before sourcing always override the file.

## Architecture

- **State:** PostgreSQL via ATC MCP server (`${ATC_HOST}:${ATC_PORT}`, configured in `config/config.yaml`)
- **Agents:** AGENTS.md definitions in `agents/` — one per role
- **Scripts:** Workflow operations in `scripts/` — launchers and utilities (spawn-supervisor.sh, gh-*.sh, etc.)
- **Config:** Central configuration in `config/config.yaml` (gitignored; example at `config/config.example.yaml`)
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

## Excluded Projects

**AIRL** and **airl-workflow** are excluded from workflow dispatch. Do not create Supervisors, dispatch issues, or spawn Workers for these repos. `~/repos/AIRL/ECOSYSTEM.md` is still read as a reference to enumerate all other projects. Exclusions are listed in `config/config.yaml` under `excluded_projects`.

## Conventions

- Agent identities follow `role:project:user:instance` format (e.g., `director:workflow:tbarnes:01`, `worker:cairli:01`)
- Worktree names follow `worker:{project}:{instance}/issue-{id}` format
- All scripts validate preconditions before modifying state
- All managed repos compile with `g3` exclusively — no `cargo` invocations inside the workflow

## Constraints

- One Supervisor active per project at a time — enforced by `mcp__atc__register_supervisor`
- Supervisors spawn parallel Workers for independent files/issues — this is the primary reason Workers exist
- Each Worker gets its own worktree and branch; multiple Workers may operate on the same project simultaneously if they touch independent files
- Leaf repos: Supervisor merges to main after Critic approval
- Library repos (AIRL, CairLI, AIRL_castle): Director merges after downstream regression check
- Cross-repo dependencies always route through the Director
