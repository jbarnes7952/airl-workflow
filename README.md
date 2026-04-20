# airl-workflow

Multi-agent workflow orchestration for the AIRL project ecosystem. A single **Director** session coordinates development across 12 repos using per-repo **Supervisors**, ephemeral **Workers**, and adversarial **Critics** — all spawned as Claude Code subagents.

## Architecture

```
User
  |  (spec intake, clarification, escalation decisions)
  v
Director (single Claude Code session)
  |
  |-- Supervisor:AIRL (subagent)
  |     |-- Worker (sub-subagent)  \
  |     |-- Worker (sub-subagent)   > parallel implementation
  |     '-- Critic (sub-subagent)  --- review gate, trivial fixes handled internally
  |
  |-- Supervisor:CairLI (subagent)
  |     |-- Worker (sub-subagent)
  |     '-- Critic (sub-subagent)
  |
  '-- ...up to 5 Supervisors in parallel
```

**Director** — user-facing session. Handles spec intake, issue decomposition, dispatch to Supervisors, final approval, merge, and cross-repo coordination. All cross-repo dependencies route through the Director.

**Supervisors** — ephemeral, one per repo. Receive a batch of issues, spawn parallel Workers, run Critic review, handle trivial fix cycles internally (max 2 rounds), and report clean completions or substantive escalations to the Director.

**Workers** — ephemeral, one per issue. Create a git worktree, implement the change, run tests, report back to their Supervisor.

**Critic** — ephemeral, spawned by each Supervisor after Workers complete. Adversarial review — classifies findings as Blocking (with named categories) or Advisory. Trivial blocks are fixed internally; substantive blocks escalate to the Director.

No persistent agent sessions. No tmux. No inter-agent messaging protocol. The Director calls shell scripts for state transitions and spawns subagents via Claude Code's Agent tool.

## Quick Start

```bash
# Launch the Director
./airl-director.sh

# Then give it work:
#   "Here's a spec at ~/Downloads/my-feature.md for the airline project"
#   "Fix the README typo in CairLI"
#   "Build the MCP workflow server in AirTraffic — spec is at ~/repos/airtools/docs/..."
```

The Director reads the spec, asks clarifying questions, decomposes into issues, dispatches Supervisors, reviews their output, and merges.

## Project Registry

| Repo | Language | Purpose |
|------|----------|---------|
| `repos/AIRL` | Rust + AIRL | Core language; produces g3 compiler |
| `repos/CairLI` | AIRL | CLI framework |
| `repos/airline` | AIRL | Async framework |
| `repos/AIRL_castle` | AIRL | Kafka SDK |
| `repos/airl_kafka_cli` | AIRL | Kafka CLI client (AirLift) |
| `repos/AirTraffic` | AIRL | MCP server framework |
| `repos/AIReqL` | AIRL | HTTP client library |
| `repos/airtools` | AIRL | Static analysis linter + LSP |
| `repos/AIRLchart` | AIRL | Code visualization (Graphviz DOT) |
| `repos/AIRL_bench` | AIRL | Code generation benchmark harness |
| `repos/kafka_sdk_bench` | AIRL + Python | Kafka SDK performance benchmark |
| `repos/AIRLOS` | C + asm | Capability-based microkernel |

## Workflow

1. **Intake** — User gives Director a spec. Director clarifies, decomposes into per-repo issues.
2. **Dispatch** — `mcp__atc__dispatch_issue` records state. Director spawns a Supervisor per repo.
3. **Parallelize** — Supervisor analyzes issue dependencies, spawns parallel Workers where possible.
4. **Implement** — Workers create git worktrees, implement, test, report to Supervisor.
5. **Review** — Supervisor spawns Critic. Trivial fixes handled internally (max 2 cycles).
6. **Merge (leaf repos)** — Supervisor squash-merges to main, runs tests. Reports "merged" to Director. Director bumps version.
7. **Merge (library repos)** — Supervisor reports "ready to merge." Director runs downstream regression checks, then merges if clean.
8. **Escalation** — Substantive Critic blocks are presented to user with options: re-scope, cancel, re-assign.
9. **Cross-repo** — Requirement Specs route through Director to target repo's Supervisor.

## State

- **Ecosystem registry:** `~/repos/AIRL/ECOSYSTEM.md` (canonical — dependency graph, capability map, merge authority)
- **Database:** ATC Postgres (192.168.0.135:8765)
- **Artifacts:** Generated specs, submissions, reviews, approvals in `artifacts/` (gitignored)
- **Agent definitions:**
  - `agents/director.md` — Director system prompt
  - `.claude/agents/supervisor.md` — per-repo Supervisor subagent (spawns Workers + Critic)
  - `.claude/agents/worker.md` — Worker subagent (implements one issue)
  - `.claude/agents/critic.md` — Critic subagent (spawned by Supervisor for review)

## Scripts

See `agents/director-v2.md` for the v2 MCP tool reference.

## Build Constraints

- **repos/AIRL** uses `cargo` and the bootstrap build
- **repos/AIRLOS** uses C toolchain (gcc, make, QEMU)
- **All other repos** compile exclusively with `g3` (`~/repos/AIRL/g3`)
- `dispatch.sh` automatically verifies g3 availability for non-AIRL/AIRLOS projects

## Conventions

- Agent identities: `role:project:instance` (e.g., `worker:cairli:01`)
- Worktree names: `worker:{project}:{instance}/issue-{id}`
- AIRL issues get priority 10 (highest), all others default to 50
- One Supervisor active per project at a time
- Leaf repos: Supervisor merges to main autonomously after Critic approval
- Library repos (AIRL, CairLI, AIRL_castle): Director merges after downstream regression check
- Cross-repo dependencies always route through the Director
