# Configuration

All environment-specific values live in `config/config.yaml`. This file is gitignored — copy `config/config.example.yaml` to get started. Shell scripts source `scripts/lib/load-config.sh` which parses it and exports env vars. Values set in the shell before sourcing always take precedence over the file.

## config/config.yaml reference

```yaml
# ATC MCP daemon
atc:
  host: 192.168.0.135       # NAS IP
  port: 8765                # ATC MCP SSE port
  mcp_url: http://192.168.0.135:8765/sse
  postgres:
    host: 192.168.0.135
    port: 5433
    user: atc
    database: atc

# Gitea forge
gitea:
  host: 192.168.0.135
  port: 8418
  url: http://192.168.0.135:8418
  org: MinimumBuilds         # Gitea org all repos live under

# Agent runtime
agents:
  max_supervisors: 5         # max concurrent Supervisors per Director
  spawn_model: claude-sonnet-4-6   # model used when spawning subprocesses
  models:
    worker: sonnet
    test_enforcer: sonnet
    critic: opus
    approver: haiku
    merger: haiku

# Timeouts
timeouts:
  dashboard_silent_seconds: 90      # heartbeat gap before agent marked silent
  supervisor_stale_minutes: 30      # gap before orphan detection triggers
  child_token_ttl_seconds: 14400    # Supervisor bearer token lifetime (4 h)
  db_connect_seconds: 5

# Local paths (~ resolved at runtime)
paths:
  repos: ~/repos
  tokens_dir: ~/.config/airl/tokens
  atc_client_env: ~/.atc-client.env
  ecosystem: ~/repos/AIRL/ECOSYSTEM.md
  g3_binary: ~/repos/AIRL/g3
  airl_stdlib: ~/repos/AIRL/stdlib
  workflow_root: /path/to/airl-workflow   # absolute path to this repo

# NAS host (used for dashboard URL: http://${NAS_HOST}:7654)
nas:
  host: 192.168.0.135

# Issue queue priorities (lower = higher priority)
priorities:
  default: 50

# Projects excluded from workflow dispatch
excluded_projects:
  - AIRL
  - airl-workflow
```

## Environment variable overrides

Every value in `config.yaml` maps to an env var. Set these before launching Claude Code or a script to override the file:

| Env var | Config key | Description |
|---|---|---|
| `ATC_MCP_URL` | `atc.mcp_url` | Full ATC SSE endpoint |
| `ATC_HOST` | `atc.host` | ATC host |
| `ATC_PORT` | `atc.port` | ATC port |
| `PGHOST` | `atc.postgres.host` | Postgres host |
| `PGPORT` | `atc.postgres.port` | Postgres port |
| `PGUSER` | `atc.postgres.user` | Postgres user |
| `PGDATABASE` | `atc.postgres.database` | Postgres database |
| `GITEA_URL` | `gitea.url` | Gitea base URL |
| `GITEA_ORG` | `gitea.org` | Gitea org |
| `ATC_SPAWN_MODEL` | `agents.spawn_model` | Model for spawned subprocesses |
| `ATC_MAX_SUPERVISORS` | `agents.max_supervisors` | Max concurrent Supervisors |
| `AIRL_TOKENS_DIR` | `paths.tokens_dir` | Directory containing role bearer tokens |
| `AIRL_WORKFLOW_ROOT` | `paths.workflow_root` | Absolute path to this repo |
| `G3_BINARY` | `paths.g3_binary` | Path to the g3 compiler |
| `AIRL_STDLIB` | `paths.airl_stdlib` | Path to AIRL stdlib directory |
| `NAS_HOST` | `nas.host` | NAS hostname/IP (dashboard URL) |

## Bearer tokens

Tokens are stored per-role in `$AIRL_TOKENS_DIR` (default `~/.config/airl/tokens/`):

```
~/.config/airl/tokens/
  director    (mode 600)
  overseer    (mode 600)
```

Supervisor and Worker tokens are ephemeral — the Director mints them on the fly via `mcp__atc__mint_child_token` and they expire after `child_token_ttl_seconds`.

To mint a role token on the NAS:

```bash
ssh user@${NAS_HOST} bash /volume1/docker/atc/bin/add-user.sh \
  --role <role> <username> [instance]
```

## ~/.atc-client.env

Scripts that connect to Postgres directly (`reconcile-orphans.sh`, `pre-shutdown-verify.sh`) also load `~/.atc-client.env` for connection credentials. This file is sourced as shell variables and can contain `PGPASSWORD` and any other libpq env vars you don't want in `config.yaml`.

Example:

```bash
PGPASSWORD=your-password
```

## ATC MCP registration

The Director's Claude Code session needs the ATC MCP server registered. This is done once per user:

```bash
claude mcp add atc --transport sse "${ATC_MCP_URL}" \
  --header "Authorization: Bearer $(cat ~/.config/airl/tokens/director)"
```

The Overseer uses a separate MCP entry (`atc-overseer`) with its own token:

```bash
claude mcp add atc-overseer --transport sse "${ATC_MCP_URL}" \
  --header "Authorization: Bearer $(cat ~/.config/airl/tokens/overseer)"
```

## Excluded projects

Projects listed under `excluded_projects` in `config.yaml` are skipped during dispatch enumeration. ECOSYSTEM.md is still read to enumerate all other projects — the exclusion only affects what gets dispatched to. Update this list to temporarily or permanently remove a project from the workflow.
