# NAS-side deployer sidecar + auto-deploy on merge

**Date:** 2026-04-18
**Scope:** airl-workflow (atc daemon, deploy/, agents, schema)
**Status:** Approved for implementation
**Issue ref:** `issue-deployer-sidecar`
**Related:**
- `feedback_atc_rebuild_breaks_mcp.md` — rebuilds sever Director MCP sessions
- `2026-04-18-supervisor-spawn-enforcement.md` — sibling enforcement work

## Problem

Today the only way to ship a code change to the running ATC daemon is:

1. Operator SSH to the NAS (`192.168.0.135`)
2. `git pull` the NAS-side checkout
3. `docker compose up -d --build atc atc-overseer atc-dashboard`
4. Wait for rebuild
5. Restart their Claude Code session because the rebuild severed MCP

Steps 1–4 are manual, undocumented in the dispatch flow, and easy to
forget — which is exactly why issues #6/#7 stayed `queued` for six
hours after their commits landed. Step 5 is structural; we can't avoid
it for the *triggering* session, but we can decouple the deploy
mechanism from any MCP session so it survives ATC restarts.

## Goals

1. **Director never SSHes to the NAS.** A Director-only MCP tool
   queues a deploy. Something else carries it out.
2. **Self-rebuild is safe.** The deploy mechanism must not depend on
   its own MCP session — rebuilding `atc` (and even rebuilding the
   deployer itself) must not deadlock the deploy.
3. **Auto-trigger on relevant merges.** When `merge_approved` lands a
   commit touching `atc/**` or `deploy/**`, a deploy is queued
   automatically. Director still has a manual override
   (`request_deploy`).
4. **Observability.** Every deploy gets a row with start time, end
   time, exit code, and a tail of the rebuild log.

## Non-goals

- Multi-NAS / staging / production split. One NAS, one deployer.
- Rolling restarts or zero-downtime deploys. ATC has no clients that
  can't reconnect; downtime during a rebuild is expected.
- Rollback automation. Bad rebuilds get fixed by another commit + deploy.

## Design

### Component A — `atc-deployer` sidecar container

New service in `deploy/docker-compose.yml`. Same image as `atc`
(reuses the Python package), different command.

```yaml
  atc-deployer:
    image: atc:0.1.0
    container_name: atc-deployer
    restart: unless-stopped
    network_mode: host
    user: "10000:10000"
    env_file:
      - /volume1/docker/atc/env/atc.env
    volumes:
      - /volume1/docker/atc/config/forges.yaml:/etc/atc/forges.yaml:ro
      - /volume1/docker/atc/config/repos.yaml:/etc/atc/repos.yaml:ro
      - /volume1/docker/atc/config/tokens.json:/etc/atc/tokens.json:ro
      - /volume1/docker/atc/logs:/var/log/atc
      - /var/run/docker.sock:/var/run/docker.sock
      - /volume1/docker/airl-workflow:/srv/airl-workflow
    environment:
      ATC_DEPLOYER_CHECKOUT: /srv/airl-workflow
      ATC_DEPLOYER_COMPOSE_FILE: /srv/airl-workflow/deploy/docker-compose.yml
      ATC_DEPLOYER_POLL_INTERVAL: "5"
    command: ["atc-deployer"]
    depends_on:
      - atc
```

#### Behavior

The deployer is a long-running Python process (`atc-deployer` console
script in `pyproject.toml`). Loop:

1. Connect to Postgres using the same env as `atc`.
2. `SELECT id, targets, reason, requested_by FROM deploy_requests
   WHERE status='pending' ORDER BY id LIMIT 1 FOR UPDATE SKIP LOCKED`
   inside a transaction.
3. If a row exists:
   a. `UPDATE ... SET status='running', claimed_by=:identity,
       claimed_at=now()` — commit.
   b. Shell out: `cd $ATC_DEPLOYER_CHECKOUT && git fetch origin &&
       git reset --hard origin/main` (no merge — deployer mirrors
       upstream main exactly; protects against dirty NAS checkouts).
   c. `docker compose -f $ATC_DEPLOYER_COMPOSE_FILE up -d --build
       <targets>`. Capture combined stdout+stderr.
   d. `UPDATE ... SET status='completed' (or 'failed'),
       completed_at=now(), exit_code=$?, log_excerpt=last 8KB of output`.
4. If no row, sleep `ATC_DEPLOYER_POLL_INTERVAL` seconds and loop.

#### Self-rebuild semantics

When the targets list includes `atc-deployer`, the in-flight deploy
will be killed mid-`docker compose up -d --build` because the new
container replaces the old one. Two safeguards:

- The DB row is `status='running'` at that point, not `pending`. If
  the deployer crashes here, the row stays `running` indefinitely.
  We recover via a startup reaper: on boot, the deployer flips any
  rows assigned to its own identity in `running` state to `failed`
  with `log_excerpt='deployer restarted mid-deploy; assume success
  if subsequent rebuild request succeeds'`. The next pending row
  picks up.
- `restart: unless-stopped` ensures the new deployer container starts
  immediately. The next poll cycle (≤5s) reaps the orphaned row and
  picks up any newly-pending requests.

This is good enough — a self-rebuild leaves *one* row in `failed` with
an explanatory log. The operator and dashboard can see it.

#### Identity & auth

- New role `deployer`. One identity: `deployer:nas:01`.
- Bearer token added to `/volume1/docker/atc/config/tokens.json`
  out-of-band by `bin/add-user.sh deployer nas 01` (extends script).
- The deployer authenticates to ATC using its own bearer (passed via
  env `ATC_BEARER_TOKEN`), so its calls are role-gated as `deployer`.
- Role-gated tools allowed for `deployer`: `deploy_claim`,
  `deploy_complete`, `heartbeat`, `register_deployer`,
  `unregister_deployer`. Nothing else.

### Component C — auto-trigger from `merge_approved`

After `merge_approved` successfully fast-forwards (or squash-merges)
to main, the same transaction:

1. Inspects the diff: `git diff --name-only <old_main>..<new_main>`.
2. If any path matches `atc/**` or `deploy/**`, calls
   `_request_deploy_impl(targets=["atc","atc-overseer","atc-dashboard","atc-deployer"],
   reason=f"auto: {issue_ref} {short_sha}", requested_by=merger_identity)`.
3. Idempotent: if there's already a `pending` row with identical
   `targets`, skip — don't pile up duplicates between back-to-back
   merges.

Director can also manually trigger via the new tool (Component B
below) for the case where ATC code didn't change but the operator
wants to force a rebuild.

### Component B — new MCP tools

In `atc/src/atc/tools/deploy.py` (new module):

```
@mcp.tool()  # role: director
async def request_deploy(
    targets: list[str] = ("atc", "atc-overseer", "atc-dashboard", "atc-deployer"),
    reason: str = "manual",
) -> dict
```
Inserts a `deploy_requests` row with `requested_by` derived from
caller identity. Returns `{id, status, targets, reason}`. Idempotent:
if a `pending` row with identical sorted targets exists, returns that
row instead of inserting (status `dedup`).

```
@mcp.tool()  # role: director
async def query_deploys(status: str = "all", limit: int = 20) -> dict
```
Lists deploy_requests rows newest-first.

```
@mcp.tool()  # role: deployer
async def deploy_claim() -> dict | None
```
Returns the same row the SQL above would; used by the deployer in
place of inline SQL so all DB schema changes stay behind ATC.

```
@mcp.tool()  # role: deployer
async def deploy_complete(
    id: int, exit_code: int, log_excerpt: str
) -> dict
```
Flips a `running` row to `completed` (exit=0) or `failed` (exit≠0).

```
@mcp.tool()  # role: deployer
async def register_deployer() -> dict
```
Same shape as `register_director`. Writes the row in `agents` so
`query_tree` shows it.

```
@mcp.tool()  # role: deployer
async def unregister_deployer(identity: str) -> dict
```
Standard cleanup.

### Schema — `010_deploy_requests.sql`

```sql
CREATE TABLE deploy_requests (
    id            BIGSERIAL PRIMARY KEY,
    targets       TEXT[]   NOT NULL,
    reason        TEXT     NOT NULL DEFAULT 'manual',
    status        TEXT     NOT NULL DEFAULT 'pending'
                     CHECK (status IN ('pending','running','completed','failed')),
    requested_by  TEXT     NOT NULL,
    claimed_by    TEXT,
    claimed_at    TIMESTAMPTZ,
    completed_at  TIMESTAMPTZ,
    exit_code     INTEGER,
    log_excerpt   TEXT,
    created_at    TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_deploy_requests_status_id
    ON deploy_requests (status, id) WHERE status IN ('pending', 'running');
```

Add a row to `agents.role` enum / check constraint to allow
`'deployer'` if not already free-form.

### Tests

All under `atc/tests/`:

| File | What it covers |
|------|----------------|
| `test_deploy_requests_schema.py` | Migration applies cleanly; columns + index present |
| `test_request_deploy.py` | New row inserted; dedup on identical pending targets |
| `test_query_deploys.py` | Filtering + ordering |
| `test_deploy_claim_complete.py` | claim is FOR UPDATE SKIP LOCKED; complete flips status |
| `test_merge_approved_auto_deploy.py` | Touching `atc/foo.py` queues a deploy; touching only `agents/foo.md` does not |
| `test_deployer_self_restart_reaper.py` | On startup, orphaned `running` rows owned by self get flipped to `failed` |

Use the existing DB-gated test pattern (see `test_close_queue_row.py`)
— extract `_request_deploy_impl`, `_deploy_claim_impl`,
`_deploy_complete_impl`, `_auto_deploy_from_merge_impl` as
module-level helpers.

### Docs

- `atc/README.md` — new section "Deployer sidecar" between "Run
  locally" and "Deploy on Synology".
- `agents/deployer.md` — role definition (one paragraph: who it is,
  where it lives, what tools it can call).
- Update `agents/director-v2.md` — replace the manual rebuild
  instructions with "call `request_deploy`" + note that auto-deploy
  fires on `atc/**` and `deploy/**` merges.
- Add memory entry: deprecate `feedback_atc_rebuild_breaks_mcp.md`'s
  "warn operator before rebuild" guidance — auto-deploy means rebuilds
  are routine; the warning becomes "expect MCP reconnect after a
  deploy touching `atc/**`".

### One-time NAS setup (operator runs)

```bash
# 1. Mint deployer bearer
ssh jbarnes@192.168.0.135
cd /volume1/docker/atc
sudo bin/add-user.sh deployer nas 01

# 2. Pull latest airl-workflow + apply schema migration
cd /volume1/docker/airl-workflow
git pull origin main
psql -h 127.0.0.1 -p 5433 -U atc -d atc -f atc/schema/010_deploy_requests.sql

# 3. Set ATC_BEARER_TOKEN for the deployer in atc.env
echo "ATC_BEARER_TOKEN=<deployer-token>" >> /volume1/docker/atc/env/atc.env

# 4. Bring up the new sidecar
cd deploy
docker compose up -d --build atc-deployer

# 5. Verify
docker logs atc-deployer | tail -20
# expected: "atc-deployer ready, polling every 5s"
```

After this, all future deploys flow through the sidecar. The operator
never SSHes again unless the sidecar itself fails.

## Acceptance criteria

- [ ] `010_deploy_requests.sql` applies cleanly against existing schema.
- [ ] `request_deploy` MCP tool inserts a row and dedups on identical
      pending targets. Director-role only.
- [ ] `query_deploys` lists rows newest-first with status filter.
- [ ] `merge_approved` calling code path now inspects diff paths and
      auto-inserts a deploy row when atc/** or deploy/** changed.
- [ ] `atc-deployer` console script polls, claims, rebuilds, records.
- [ ] `atc-deployer` self-restart reaper flips orphaned `running` rows
      to `failed` with the canonical log excerpt.
- [ ] All six test files pass against a real Postgres (DB-gated).
- [ ] `agents/deployer.md` written.
- [ ] `agents/director-v2.md` updated.
- [ ] `atc/README.md` updated.
- [ ] `bin/add-user.sh` accepts `deployer` as a role.
- [ ] Compose file change committed.
- [ ] Memory entry `feedback_atc_rebuild_breaks_mcp.md` updated to
      reflect the new flow.

## Risks & mitigations

| Risk | Mitigation |
|------|------------|
| Deployer stalls (e.g. `git fetch` hangs) | Wrap shell calls in `subprocess.run(timeout=600)`. On timeout: row → `failed`. |
| Build fails (compile error in atc) | Row → `failed` with log excerpt; previous container keeps running because `up -d` only stops the old one after the new one builds. ATC stays up on stale code. |
| Bearer token leaks | `tokens.json` is mode 0600 on the NAS, mounted read-only into containers. Same risk surface as today. |
| `git reset --hard` clobbers in-flight NAS edits | Document that `/volume1/docker/airl-workflow` is now deployer-owned; no manual edits there. Add a `.git/REFUSE_LOCAL_EDITS` marker checked by a pre-commit hook in that checkout. |
| Auto-deploy storm from a merge spree | dedup-on-pending plus the natural single-row claim serializes them. |

## Out of scope (explicit)

- Notifying running Director sessions that an ATC restart is imminent.
  (Future: `mcp__atc__broadcast` already exists; could fire a heads-up
  before the deployer starts. File as follow-up if desired.)
- Multi-tenancy. The deployer assumes one NAS checkout, one compose
  file. Generalising is future work.
