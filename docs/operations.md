# Operations

## Day-to-day

### Starting the Director

```bash
cd ~/repos/airl-workflow
./start-v2
```

`start-v2` verifies that the `atc` MCP server is connected before launching Claude. If ATC isn't reachable, it exits with a diagnostic message.

The Director runs its startup protocol automatically:
1. Health-checks Postgres
2. Registers itself in ATC
3. Links to the Overseer (standalone mode if none is active)
4. Creates a heartbeat cron

After startup, it polls the queue and waits for work.

### Giving the Director work

Speak to it naturally:

```
Here's a spec for AirMux — fix the pane resize crash described in ~/Downloads/airmux-bug.md
```

```
Add TLS support to AirGate. Spec is at artifacts/specs/airgate-tls.md
```

For cross-repo work, the Director will spawn a Researcher first if the scope is ambiguous, then decompose into per-repo issues and dispatch.

### Monitoring

**Dashboard:** `http://${NAS_HOST}:7654`

Shows the live agent tree, queue state, worktrees, and deploy history.

**ATC query tools (from inside a Director session):**

```
mcp__atc__query_tree          — active agents and hierarchy
mcp__atc__query_queue         — issue queue by status
mcp__atc__query_worktrees     — worktree status per Worker
mcp__atc__query_deploys       — deploy request history
```

**From a terminal (Postgres directly):**

```bash
# Source connection config
source scripts/lib/load-config.sh
source ~/.atc-client.env 2>/dev/null || true

# Active agents
psql -c "SELECT identity, role, project, status, last_heartbeat FROM agents WHERE status != 'idle' ORDER BY role"

# Queue
psql -c "SELECT issue_ref, project, status, assigned_to FROM issue_queue ORDER BY priority, created_at"
```

### Tmux layout

When the Director runs inside a tmux session, Supervisors open automatically in split panes (right column of the Director window). Workers open in separate named windows per project. This gives you a live view of every agent's reasoning without switching sessions.

### Shutting down cleanly

Tell the Director to shut down — it will unregister itself and any active Supervisors cleanly before exiting. If you need to kill it hard (Ctrl-C), ATC will detect the heartbeat timeout and mark the session stale. The next Director session reconciles any orphaned rows on startup.

---

## Orphan Recovery

A queue row is **orphaned** when its assigned Supervisor exits without calling `submit` — the row stays `assigned` indefinitely.

**Automatic:** The Director detects orphans every ~10 turns by checking `query_queue(assigned)` against `query_tree` — any Supervisor with status `idle` or `silent` (or whose `agent_completed` event has arrived) is a candidate. For each orphan it checks Gitea for an open PR:
- PR exists → squash-merge it, close the row as `completed`
- No PR → close as `cancelled`, re-dispatch the issue

ATC's GC task also sweeps stale `silent` agent rows after 4 h (configurable via `ATC_GC_SILENT_TTL`), providing a safety net for crashes that the Director doesn't catch.

**Manual (operator-triggered, no Director session needed):**

```bash
bash scripts/reconcile-orphans.sh
```

Requires `psql` and `GITEA_TOKEN` (or a `~/.netrc` entry for the Gitea host).

---

## Escalations

When a Critic finds a blocking issue that can't be fixed in 2 internal cycles, the Supervisor escalates to the Director, which surfaces it to you:

```
[ESCALATION] issue-042 (AirMux)
Worker summary: Added resize handler in src/pane.airl
Critic finding [Correctness]: Handler fires on every keypress, not just resize events.
  File: src/pane.airl:147

Recommended action: Re-scope — fix the event filter condition only.
Options: (1) re-scope  (2) cancel  (3) re-assign with different approach
```

Respond with your decision and the Director will act on it.

---

## Cross-repo dependencies

When a Worker identifies a change needed in another repo, it opens a Requirement Spec. These appear in the Director session:

```
[REQ-SPEC] worker:cairli:01 needs a change in AirTraffic
Justification: CairLI's new streaming API requires an MCP tool update in AirTraffic
Spec: artifacts/req-specs/REQ-cairli-airtraffic-001.md
```

The Director routes this to the AirTraffic Supervisor. The CairLI Worker is blocked until the dependency resolves.

---

## Deploy operations

ATC infrastructure deploys are queued automatically when a merge touches `atc/**` or `deploy/**`. The Deployer sidecar on the NAS picks them up and rebuilds the relevant containers.

**To trigger a manual rebuild:**

Inside a Director session:
```
mcp__atc__request_deploy
```

Or with specific targets:
```
mcp__atc__request_deploy(targets=["atc", "atc-dashboard"])
```

**To check deploy status:**
```
mcp__atc__query_deploys(status="all", limit=10)
```

When the `atc` container itself is rebuilt, the Director's MCP connection drops (expected). Reconnect via `/mcp` and call `query_deploys` to confirm the outcome.

---

## Adding a project to the workflow

1. Add the project to `~/repos/AIRL/ECOSYSTEM.md` with correct `merge_authority`, `language`, and dependency entries
2. Ensure the repo has a `CLAUDE.md` with build instructions, conventions, and architecture notes
3. Clone it into `~/repos/<project-name>`
4. The Director picks it up automatically at next dispatch — no workflow config change needed

To temporarily exclude a project without removing it from ECOSYSTEM.md, add it to `excluded_projects` in `config/config.yaml`.

---

## Merge authority

Determined by ECOSYSTEM.md per repo:

| Authority | Who merges | When |
|---|---|---|
| `leaf` | Supervisor | Immediately after Critic approval, no downstream check |
| `director` | Director | After Supervisor reports ready + downstream regression check passes |

Library repos (those with downstream dependents) always require Director merge to ensure nothing breaks.

---

## Recovery from ATC rebuild

If the ATC container is rebuilt mid-session (e.g. after a deploy), the SSE connection drops. In the Director session:

1. Type `/mcp` to reconnect
2. Call `mcp__atc__health_check` to verify
3. Call `mcp__atc__register_director` again (re-registers the row)
4. Resume normal operation — queue state is intact in Postgres

---

## Viewing logs

Agent output is logged to `/var/log/atc/agents/` on the NAS (mounted via Docker volume). Each Supervisor and Worker gets a log file named by identity.

Token usage per agent is recorded in the `agent_usage` table and pushed to Loki for Grafana dashboards.
