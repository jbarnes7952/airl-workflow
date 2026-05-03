# airl-workflow

Multi-agent development orchestration for the AIRL ecosystem. A **Director** session coordinates work across multiple repos using per-repo **Supervisors**, ephemeral **Workers**, adversarial **Critics**, and a **Test Enforcer** — all backed by a central Postgres state store (**ATC**).

## Documentation

- **[Getting Started](docs/getting-started.md)** — prerequisites, setup, launching the Director
- **[Architecture](docs/architecture.md)** — agents, ATC state model, token hierarchy, worktree isolation
- **[Configuration](docs/configuration.md)** — `config/config.yaml`, env var overrides, bearer tokens
- **[Workflow](docs/workflow.md)** — end-to-end flow: intake → dispatch → implement → review → merge
- **[Operations](docs/operations.md)** — monitoring, orphan recovery, escalations, deploy operations

## Quick start

```bash
cp config/config.example.yaml config/config.yaml   # edit for your environment
./start-v2                                          # launch the Director
```

## Agent hierarchy

```
Overseer  (optional — fleet monitor, escalation triage)
  │
Director  (one per operator session)
  │
  ├── Supervisor:repo-a  (spawned subprocess, scoped bearer token)
  │     ├── Worker       (parallel subagents, one per file chunk)
  │     ├── Test Enforcer
  │     └── Critic
  └── Supervisor:repo-b
        └── ...
```

## State

All coordination state lives in ATC (Postgres). Agents are stateless — they can crash and restart without losing progress. The dashboard runs at `http://${NAS_HOST}:7654`.

## Project registry

See **`~/repos/AIRL/ECOSYSTEM.md`** for the authoritative project list — dependency graph, merge authority, and language per repo. The workflow reads this at dispatch time; do not maintain a copy here.

## Agent definitions

Processes and standalone sessions live in `agents/`; subagents (spawned via `Agent(subagent_type=...)`) live in `.claude/agents/`.

| File | Role |
|---|---|
| `agents/director-v2.md` | Director — intake, dispatch, merge, cross-repo coordination |
| `agents/supervisor.md` | Supervisor — per-repo implementation lead (subprocess) |
| `agents/overseer.md` | Overseer — fleet monitor |
| `agents/deployer.md` | Deployer — ATC infrastructure sidecar |
| `.claude/agents/worker.md` | Worker — single-issue implementor (subagent) |
| `.claude/agents/critic.md` | Critic — adversarial review (subagent) |
| `.claude/agents/test-enforcer.md` | Test Enforcer — coverage gate (subagent) |
| `.claude/agents/researcher.md` | Researcher — read-only codebase analysis (subagent) |
