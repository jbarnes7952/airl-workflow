# ATC Dashboard Data Sources

## REST API (no auth required)
Base: `http://192.168.0.135:7654`

| Endpoint | Returns |
|----------|---------|
| `GET /api/data` | Full workflow state — stats, issues, agent tree, worktrees, users |
| `GET /api/repos` | Per-repo metadata stubs |
| `GET /api/gitea-repos` | Live Gitea repo list with last commit info (60s cached) |

`/api/data` is the main one — it returns the full agent tree with parent/child relationships already resolved, plus issue queue, stats, and worktrees in a single payload. **Poll this at whatever interval you want (5–30s).**

---

## Agent Tree Shape (from `/api/data`)

The `agents` array in the response is a flat list. Relationships are expressed via `parent_identity`:

```
overseer:jbarnes:01                              (role: overseer, parent: null)
  └── director:workflow:jbarnes:01               (role: director, parent: overseer:...)
        └── supervisor:airl-workflow:jbarnes:01  (role: supervisor, parent: director:...)
              ├── worker:airl-workflow:jbarnes:01
              └── test-enforcer:airl-workflow:jbarnes:01
```

**Key fields per agent:**
```json
{
  "identity": "supervisor:airl-workflow:jbarnes:01",
  "role": "supervisor | director | overseer | worker | test-enforcer | researcher | deployer",
  "status": "active | idle | silent | silent_parent | blocked",
  "project": "airl-workflow",
  "issue_ref": "airl-workflow-22",
  "chunk_id": "0",
  "parent_identity": "director:workflow:jbarnes:01",
  "heartbeat_at": "2026-04-19 16:11:42",
  "tokens_in_total": 0,
  "tokens_out_total": 0,
  "turns_total": 0,
  "capabilities": { "host": "the-cube", "user": "jbarnes" }
}
```

---

## Postgres (direct, if you want richer queries)
`postgresql://atc@192.168.0.135:5433/atc` (no password from LAN)

### Key Tables

```sql
-- Agent hierarchy + live status
agents (
  identity          TEXT PRIMARY KEY,
  role              TEXT,   -- director | supervisor | worker | overseer | test-enforcer | researcher | deployer
  project           TEXT,
  status            TEXT,   -- active | idle | silent | silent_parent | blocked
  parent_identity   TEXT,   -- FK → agents.identity (builds the tree)
  heartbeat_at      TEXT,
  tokens_in_total   BIGINT,
  tokens_out_total  BIGINT,
  turns_total       BIGINT,
  capabilities      JSONB,  -- {"host": "...", "user": "...", "checkouts": [...]}
  issue_ref         TEXT,
  chunk_id          TEXT,
  created_at        TEXT,
  updated_at        TEXT
)

-- Work queue
issue_queue (
  id          BIGINT,
  issue_ref   TEXT,
  project     TEXT,
  title       TEXT,
  status      TEXT,   -- queued | assigned | completed | cancelled
  assigned_to TEXT,   -- FK → agents.identity
  priority    INT,
  job_type    TEXT,   -- implement | research | fix
  created_at  TEXT,
  updated_at  TEXT
)

-- Deploy pipeline
deploy_requests (
  id           BIGINT,
  targets      TEXT[],  -- e.g. ["atc", "atc-dashboard", "atc-overseer"]
  reason       TEXT,
  status       TEXT,    -- pending | running | completed | failed
  requested_by TEXT,
  claimed_by   TEXT,
  claimed_at   TEXT,
  completed_at TEXT,
  exit_code    INT,
  log_excerpt  TEXT,
  created_at   TEXT
)

-- Token usage per turn (populated by Claude Code stop hooks)
agent_usage (
  id                          BIGINT,
  identity                    TEXT,
  input_tokens                INT,
  output_tokens               INT,
  cache_read_input_tokens     INT,
  cache_creation_input_tokens INT,
  session_id                  TEXT,
  turn_uuid                   TEXT UNIQUE,
  logged_at                   TEXT
)
```

---

## Current Live State (as of 2026-04-19)

- **28 total issues**: 2 assigned, 3 queued, 23 completed
- **Active agents**: Overseer → Director → Supervisor → 3 Workers/TEs
- **Agent tree depth**: 4 levels
- **Deploy requests**: 3 pending (deployer daemon not yet running)

---

## Visualization Notes

- Build tree from `parent_identity` — it's a self-referencing FK
- Color by `role` (overseer/director/supervisor/worker/etc.)
- Pulse or highlight `active` nodes; grey out `idle`; red for `silent`/`blocked`
- Each node can show: identity (short form), project, issue_ref, heartbeat age
- Edges represent the `parent_identity` relationship
- The `/api/data` endpoint returns a `depth` field already computed for each agent
