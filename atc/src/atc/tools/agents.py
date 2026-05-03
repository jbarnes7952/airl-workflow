"""Phase 2 — agent lifecycle + tree observability.

Tools:
  register_director(host, arch, user, claude_account, checkouts, build_tools, max_supervisors)
  register_supervisor(identity, project, status='provisioning')
  register_supervisor_self(project)   — called from supervisor SessionStart hook
  register_worker(identity, project, issue_ref, chunk_id='0', status='provisioning')
  register_worker_self(project, issue_ref, chunk_id='0')   — called from worker SessionStart hook
  register_researcher(identity)
  register_researcher_self()          — called from researcher SessionStart hook
  register_test_enforcer(identity, worker_id, issue_ref)
  register_critic(identity, issue_ref)
  unregister_{director,supervisor,worker,researcher,test_enforcer,critic}(identity?)
  heartbeat()
  query_tree(root_identity?, active_only=True)

Resource:
  atc://tree   — live JSON snapshot of the active agent tree.

Registration lifecycle:
  Director pre-spawn:  register_supervisor(status='provisioning')  → row = provisioning
  Supervisor boot:     register_supervisor_self(project)           → row = active
  Supervisor stop:     unregister_supervisor (Stop hook)           → row = idle
  Crash/SIGKILL:       pane-exited tmux hook calls unregister via Director token
"""

from __future__ import annotations

import asyncio
import json
import logging
import os
import uuid
from typing import Any

import asyncpg
import httpx
from mcp.server.fastmcp import FastMCP

from atc.context import require_caller

log = logging.getLogger("atc.tools.agents")


async def _insert_with_unique_violation_handling(
    conn: asyncpg.Connection,
    sql: str,
    *args: Any,
    conflict_message: str,
) -> dict[str, Any]:
    try:
        row = await conn.fetchrow(sql, *args)
    except asyncpg.UniqueViolationError as exc:
        raise ValueError(conflict_message) from exc
    return dict(row)


async def _push_token_metrics(identity: str, row: asyncpg.Record, reason: str) -> None:
    """Push token usage as a structured Loki log line. Best-effort, never blocks."""
    loki_url = os.environ.get("LOKI_URL", "http://127.0.0.1:3100")
    payload = {
        "streams": [{
            "stream": {
                "job": "atc-metrics",
                "agent": identity,
                "event": reason,
            },
            "values": [[
                str(int(asyncio.get_event_loop().time() * 1e9)),
                json.dumps({
                    "identity": identity,
                    "tokens_in": row.get("tokens_in_total", 0),
                    "tokens_out": row.get("tokens_out_total", 0),
                    "turns": row.get("turns_total", 0),
                    "last_usage_at": str(row.get("last_usage_at", "")),
                    "event": reason,
                }),
            ]],
        }]
    }
    try:
        async with httpx.AsyncClient(timeout=5.0) as client:
            await client.post(f"{loki_url}/loki/api/v1/push", json=payload)
    except Exception:
        pass  # Loki push is best-effort; never block agent operations


async def _tree_impl(
    pool: asyncpg.Pool,
    root_identity: str | None = None,
    active_only: bool = True,
) -> dict[str, Any]:
    if active_only:
        seed_filter = "AND status IN ('active','blocked','provisioning')"
        recur_filter = "AND a.status IN ('active','blocked','provisioning')"
    else:
        seed_filter = recur_filter = ""
    if root_identity:
        seed = "identity = $1"
        args: tuple[Any, ...] = (root_identity,)
    else:
        seed = "parent_identity IS NULL"
        args = ()

    sql = f"""
        WITH RECURSIVE tree AS (
            SELECT identity, user_id, role, project, issue_ref, chunk_id,
                   status, parent_identity, heartbeat_at, capabilities,
                   created_at, updated_at, 0 AS depth
              FROM agents
             WHERE {seed} {seed_filter}
            UNION ALL
            SELECT a.identity, a.user_id, a.role, a.project, a.issue_ref, a.chunk_id,
                   a.status, a.parent_identity, a.heartbeat_at, a.capabilities,
                   a.created_at, a.updated_at, t.depth + 1
              FROM agents a
              JOIN tree t ON a.parent_identity = t.identity
             WHERE TRUE {recur_filter}
        )
        SELECT * FROM tree ORDER BY depth, parent_identity, identity
    """
    async with pool.acquire() as conn:
        rows = await conn.fetch(sql, *args)
    _ROLES_REQUIRING_PARENT = frozenset(
        {"supervisor", "worker", "researcher", "critic", "test-enforcer"}
    )
    agents = []
    for r in rows:
        d = dict(r)
        d["orphan"] = (
            d["role"] in _ROLES_REQUIRING_PARENT and d["parent_identity"] is None
        )
        agents.append(d)
    return {"agents": agents, "count": len(agents)}


async def _register_supervisor_impl(
    pool: asyncpg.Pool,
    caller_identity: str,
    identity: str,
    project: str,
    status: str = "active",
) -> dict[str, Any]:
    """Core supervisor registration. UPSERT on identity so re-registering the
    same identity (after unregister left it idle) flips it back to the given
    status. The partial unique index `uq_active_supervisor_per_project` rejects
    a *different* active/provisioning supervisor trying to own the same project.
    """
    if not identity.startswith("supervisor:"):
        raise ValueError(f"identity must start with 'supervisor:', got {identity!r}")
    async with pool.acquire() as conn:
        try:
            row = await conn.fetchrow(
                """
                INSERT INTO agents (identity, user_id, role, project, parent_identity,
                                    status, heartbeat_at, created_at, updated_at)
                VALUES ($1, 'default', 'supervisor', $2, $3,
                        $4, datetime_now(), datetime_now(), datetime_now())
                ON CONFLICT (identity) DO UPDATE SET
                    project = EXCLUDED.project,
                    parent_identity = EXCLUDED.parent_identity,
                    status = $4,
                    heartbeat_at = datetime_now(),
                    updated_at = datetime_now()
                RETURNING identity, role, project, parent_identity, status, created_at;
                """,
                identity, project, caller_identity, status,
            )
        except asyncpg.UniqueViolationError as exc:
            owner = await conn.fetchval(
                "SELECT identity FROM agents "
                "WHERE role='supervisor' AND project=$1 "
                "AND status IN ('active','provisioning') AND identity != $2",
                project, identity,
            )
            raise ValueError(
                f"project {project!r} already has active/provisioning supervisor {owner!r}",
            ) from exc
    return dict(row)


async def _register_worker_impl(
    pool: asyncpg.Pool,
    caller_identity: str,
    identity: str,
    project: str,
    issue_ref: str,
    chunk_id: str = "0",
    status: str = "active",
) -> dict[str, Any]:
    """Core worker registration. UPSERT on identity; the partial unique index
    `uq_active_worker_per_chunk` still rejects a *different* active worker
    trying to own the same (issue_ref, chunk_id).
    """
    if not identity.startswith("worker:"):
        raise ValueError(f"identity must start with 'worker:', got {identity!r}")
    async with pool.acquire() as conn:
        sup_project = await conn.fetchval(
            "SELECT project FROM agents WHERE identity = $1",
            caller_identity,
        )
        if sup_project != project:
            raise ValueError(
                f"caller supervisor's project {sup_project!r} does not match "
                f"requested project {project!r}",
            )
        try:
            row = await conn.fetchrow(
                """
                INSERT INTO agents (identity, user_id, role, project, issue_ref, chunk_id,
                                    parent_identity, status, heartbeat_at,
                                    created_at, updated_at)
                VALUES ($1, 'default', 'worker', $2, $3, $4, $5,
                        $6, datetime_now(), datetime_now(), datetime_now())
                ON CONFLICT (identity) DO UPDATE SET
                    project = EXCLUDED.project,
                    issue_ref = EXCLUDED.issue_ref,
                    chunk_id = EXCLUDED.chunk_id,
                    parent_identity = EXCLUDED.parent_identity,
                    status = $6,
                    heartbeat_at = datetime_now(),
                    updated_at = datetime_now()
                RETURNING identity, role, project, issue_ref, chunk_id,
                          parent_identity, status, created_at;
                """,
                identity, project, issue_ref, chunk_id, caller_identity, status,
            )
        except asyncpg.UniqueViolationError as exc:
            owner = await conn.fetchval(
                "SELECT identity FROM agents "
                "WHERE role='worker' AND issue_ref=$1 AND chunk_id=$2 "
                "AND status='active' AND identity != $3",
                issue_ref, chunk_id, identity,
            )
            raise ValueError(
                f"issue {issue_ref!r} chunk {chunk_id!r} already has active "
                f"worker {owner!r}",
            ) from exc
    return dict(row)


async def _register_researcher_impl(
    pool: asyncpg.Pool,
    caller_identity: str,
    identity: str,
    status: str = "active",
) -> dict[str, Any]:
    """Core researcher registration. UPSERT on identity; no per-project
    uniqueness constraint for researchers."""
    if not identity.startswith("researcher:"):
        raise ValueError(f"identity must start with 'researcher:', got {identity!r}")
    async with pool.acquire() as conn:
        row = await conn.fetchrow(
            """
            INSERT INTO agents (identity, user_id, role, parent_identity,
                                status, heartbeat_at, created_at, updated_at)
            VALUES ($1, 'default', 'researcher', $2,
                    $3, datetime_now(), datetime_now(), datetime_now())
            ON CONFLICT (identity) DO UPDATE SET
                parent_identity = EXCLUDED.parent_identity,
                status = $3,
                heartbeat_at = datetime_now(),
                updated_at = datetime_now()
            RETURNING identity, role, parent_identity, status, created_at;
            """,
            identity, caller_identity, status,
        )
    return dict(row)


async def _register_test_enforcer_impl(
    pool: asyncpg.Pool,
    caller_identity: str,
    identity: str,
    worker_id: str,
    issue_ref: str,
) -> dict[str, Any]:
    """Core test-enforcer registration. UPSERT on identity."""
    if not identity.startswith("test-enforcer:"):
        raise ValueError(
            f"identity must start with 'test-enforcer:', got {identity!r}",
        )
    async with pool.acquire() as conn:
        row = await conn.fetchrow(
            """
            INSERT INTO agents (identity, user_id, role, issue_ref, parent_identity,
                                status, heartbeat_at, created_at, updated_at)
            VALUES ($1, 'default', 'test-enforcer', $2, $3,
                    'active', datetime_now(), datetime_now(), datetime_now())
            ON CONFLICT (identity) DO UPDATE SET
                issue_ref = EXCLUDED.issue_ref,
                parent_identity = EXCLUDED.parent_identity,
                status = 'active',
                heartbeat_at = datetime_now(),
                updated_at = datetime_now()
            RETURNING identity, role, issue_ref, parent_identity, status, created_at;
            """,
            identity, issue_ref, caller_identity,
        )
    return {**dict(row), "worker_id": worker_id}


async def _register_critic_impl(
    pool: asyncpg.Pool,
    caller_identity: str,
    identity: str,
    issue_ref: str,
) -> dict[str, Any]:
    """Core critic registration. UPSERT on identity."""
    if not identity.startswith("critic:"):
        raise ValueError(f"identity must start with 'critic:', got {identity!r}")
    async with pool.acquire() as conn:
        row = await conn.fetchrow(
            """
            INSERT INTO agents (identity, user_id, role, issue_ref, parent_identity,
                                status, heartbeat_at, created_at, updated_at)
            VALUES ($1, 'default', 'critic', $2, $3,
                    'active', datetime_now(), datetime_now(), datetime_now())
            ON CONFLICT (identity) DO UPDATE SET
                issue_ref = EXCLUDED.issue_ref,
                parent_identity = EXCLUDED.parent_identity,
                status = 'active',
                heartbeat_at = datetime_now(),
                updated_at = datetime_now()
            RETURNING identity, role, issue_ref, parent_identity, status, created_at;
            """,
            identity, issue_ref, caller_identity,
        )
    return dict(row)


async def _unregister(
    conn: asyncpg.Connection,
    target_identity: str,
    caller_identity: str,
) -> dict[str, Any]:
    """Mark an agent idle. Caller must be the target itself or its direct parent."""
    if target_identity != caller_identity:
        parent = await conn.fetchval(
            "SELECT parent_identity FROM agents WHERE identity = $1",
            target_identity,
        )
        if parent != caller_identity:
            raise PermissionError(
                f"{caller_identity!r} cannot unregister {target_identity!r} "
                f"— not self or direct parent (actual parent={parent!r})",
            )
    # Wrap everything in a single transaction so that a crash between the UPDATE
    # and the agent_completed INSERT cannot leave the agent idle with no event
    # fired (which would stall the Director's queue reconciliation permanently).
    async with conn.transaction():
        row = await conn.fetchrow(
            """UPDATE agents SET status='idle', updated_at=datetime_now()
               WHERE identity=$1
               RETURNING identity, status, updated_at, parent_identity,
                         role, project, issue_ref,
                         tokens_in_total, tokens_out_total,
                         turns_total, last_usage_at;""",
            target_identity,
        )
        if row is None:
            raise ValueError(f"no agent with identity {target_identity!r}")
        # Revoke any live ephemeral tokens for the departing agent and audit the
        # action. The UPDATE may affect 0 rows if the target used a static token
        # (e.g. Director) — that's fine; we still record the intent.
        await conn.execute(
            "UPDATE ephemeral_tokens SET revoked_at = datetime_now() "
            "WHERE identity = $1 AND revoked_at IS NULL;",
            target_identity,
        )
        await conn.execute(
            "INSERT INTO audit_log (actor, action, target, detail, logged_at) "
            "VALUES ($1, 'revoke_ephemeral_tokens', $2, NULL, datetime_now());",
            caller_identity, target_identity,
        )
        # Notify the parent that this agent has completed. Fire-and-forget INSERT
        # into agent_events; the parent's next query_events call will see it.
        # Only emitted when a parent exists (Directors have no parent and must
        # not emit this event on their own unregister).
        parent_identity = row["parent_identity"]
        if parent_identity is not None:
            await conn.execute(
                """
                INSERT INTO agent_events
                    (event_id, from_identity, to_identity,
                     event_type, payload, status, created_at)
                VALUES ($1, $2, $3, 'agent_completed', $4::jsonb,
                        'pending', datetime_now())
                """,
                str(uuid.uuid4()),
                target_identity,
                parent_identity,
                json.dumps({
                    "role":         row["role"],
                    "project":      row["project"],
                    "issue_ref":    row["issue_ref"],
                    "tokens_in":    row["tokens_in_total"],
                    "tokens_out":   row["tokens_out_total"],
                    "turns":        row["turns_total"],
                    "final_status": "idle",
                }),
            )
    asyncio.create_task(_push_token_metrics(target_identity, row, "shutdown"))
    return dict(row)


def register_tools(mcp: FastMCP, state: Any) -> None:
    """Attach Phase 2 tools to the FastMCP instance. `state` carries the pool."""

    # ────────────────────────── registration ──────────────────────────

    @mcp.tool()
    async def register_director(
        host: str,
        arch: str,
        user: str,
        claude_account: str | None = None,
        checkouts: list[str] | None = None,
        build_tools: list[str] | None = None,
        max_supervisors: int = 5,
    ) -> dict[str, Any]:
        """Register (or refresh) the calling Director's presence and capabilities.

        Idempotent. First call INSERTs the agents row; subsequent calls UPDATE
        host/arch/capabilities and bump heartbeat. Identity comes from the
        bearer token — callers can't spoof it.
        """
        caller = require_caller(role="director")
        caps = {
            "user": user,
            "claude_account": claude_account,
            "checkouts": checkouts or [],
            "build_tools": build_tools or [],
            "max_supervisors": max_supervisors,
        }
        async with state.pool.acquire() as conn:
            row = await conn.fetchrow(
                """
                INSERT INTO agents (identity, user_id, role, arch, host, capabilities,
                                    status, heartbeat_at, created_at, updated_at)
                VALUES ($1, 'default', 'director', $2, $3, $4::jsonb,
                        'active', datetime_now(), datetime_now(), datetime_now())
                ON CONFLICT (identity) DO UPDATE SET
                    arch = EXCLUDED.arch,
                    host = EXCLUDED.host,
                    capabilities = EXCLUDED.capabilities,
                    status = 'active',
                    heartbeat_at = datetime_now(),
                    updated_at = datetime_now()
                RETURNING identity, role, status, heartbeat_at, created_at, updated_at;
                """,
                caller.identity, arch, host, json.dumps(caps),
            )
        return dict(row)

    @mcp.tool()
    async def register_supervisor(
        identity: str,
        project: str,
        status: str = "provisioning",
    ) -> dict[str, Any]:
        """Reserve a Supervisor slot. Directors call this before spawning the subprocess.

        Default status is 'provisioning' — the slot is held atomically while the
        subprocess boots. The supervisor's own SessionStart hook flips it to 'active'
        via register_supervisor_self. Pass status='active' for admin/recovery paths.

        UPSERTs on identity — re-registering the same identity (after unregister
        left it idle) flips it back to the given status. Fails if a *different*
        active/provisioning Supervisor already exists for this project.
        """
        caller = require_caller(role="director")
        return await _register_supervisor_impl(
            state.pool, caller.identity, identity, project, status=status,
        )

    @mcp.tool()
    async def register_supervisor_self(project: str) -> dict[str, Any]:
        """Called from the supervisor's SessionStart hook to flip its row active.

        The caller's identity (from the bearer token) must match an existing
        provisioning or idle row for this project. If the parent skipped
        pre-registration (admin recovery), inserts a new active row directly.
        Refuses if the token has no parent_identity.
        """
        caller = require_caller(role="supervisor")
        if not caller.parent_identity:
            raise PermissionError("ephemeral token has no parent — refusing")
        return await _register_supervisor_impl(
            state.pool, caller.parent_identity, caller.identity, project,
            status="active",
        )

    @mcp.tool()
    async def register_worker(
        identity: str,
        project: str,
        issue_ref: str,
        chunk_id: str = "0",
        status: str = "provisioning",
    ) -> dict[str, Any]:
        """Reserve a Worker slot under the calling Supervisor.

        Default status is 'provisioning'. The worker's SessionStart hook flips
        it to 'active' via register_worker_self. Pass status='active' for
        admin/recovery paths.

        UPSERTs on identity. Fails if a *different* active Worker owns the
        same (issue_ref, chunk_id). Caller's project must match the requested project.
        """
        caller = require_caller(role="supervisor")
        return await _register_worker_impl(
            state.pool, caller.identity, identity, project, issue_ref, chunk_id,
            status=status,
        )

    @mcp.tool()
    async def register_worker_self(
        project: str,
        issue_ref: str,
        chunk_id: str = "0",
    ) -> dict[str, Any]:
        """Called from the worker's SessionStart hook to flip its row active.

        The caller's identity (from the bearer token) must match an existing
        provisioning or idle row. If the parent skipped pre-registration
        (admin recovery), inserts a new active row directly.
        """
        caller = require_caller(role="worker")
        if not caller.parent_identity:
            raise PermissionError("ephemeral token has no parent — refusing")
        return await _register_worker_impl(
            state.pool, caller.parent_identity,
            caller.identity, project, issue_ref, chunk_id,
            status="active",
        )

    @mcp.tool()
    async def register_researcher(identity: str) -> dict[str, Any]:
        """Reserve a Researcher slot under the calling Director.

        Default status is 'provisioning'. The researcher's SessionStart hook
        flips it to 'active' via register_researcher_self.
        """
        caller = require_caller(role="director")
        return await _register_researcher_impl(
            state.pool, caller.identity, identity, status="provisioning",
        )

    @mcp.tool()
    async def register_researcher_self() -> dict[str, Any]:
        """Called from the researcher's SessionStart hook to flip its row active."""
        caller = require_caller(role="researcher")
        if not caller.parent_identity:
            raise PermissionError("ephemeral token has no parent — refusing")
        return await _register_researcher_impl(
            state.pool, caller.parent_identity, caller.identity,
            status="active",
        )

    @mcp.tool()
    async def register_test_enforcer(
        identity: str,
        worker_id: str,
        issue_ref: str,
    ) -> dict[str, Any]:
        """Spawn a Test Enforcer under the calling Supervisor, linked to a Worker."""
        caller = require_caller(role="supervisor")
        return await _register_test_enforcer_impl(
            state.pool, caller.identity, identity, worker_id, issue_ref,
        )

    @mcp.tool()
    async def register_critic(
        identity: str,
        issue_ref: str,
    ) -> dict[str, Any]:
        """Spawn a Critic under the calling Supervisor for a given issue."""
        caller = require_caller(role="supervisor")
        return await _register_critic_impl(
            state.pool, caller.identity, identity, issue_ref,
        )

    # ────────────────────────── heartbeat ──────────────────────────

    @mcp.tool()
    async def heartbeat() -> dict[str, Any]:
        """Mark the calling agent as alive. Call every ~30s.

        Pure telemetry — bumps heartbeat_at and returns current usage stats.
        Liveness is now tracked via process-exit signals (Stop hook, EXIT trap,
        pane-exited hook), not heartbeat age. If no agents row exists, raises
        — the caller should register first.
        """
        caller = require_caller()
        async with state.pool.acquire() as conn:
            row = await conn.fetchrow(
                """
                UPDATE agents
                   SET heartbeat_at = datetime_now(),
                       updated_at   = datetime_now()
                 WHERE identity = $1
                RETURNING identity, role, status, heartbeat_at, tokens_in_total,
                          tokens_out_total, turns_total, last_usage_at;
                """,
                caller.identity,
            )
            if row is None:
                raise ValueError(
                    f"heartbeat called by {caller.identity!r} but no agents row "
                    f"exists — call register_{caller.role} first.",
                )
        asyncio.create_task(_push_token_metrics(caller.identity, row, "heartbeat"))
        return dict(row)

    # ────────────────────────── unregistration ──────────────────────────

    @mcp.tool()
    async def unregister_director(identity: str | None = None) -> dict[str, Any]:
        caller = require_caller(role="director")
        target = identity or caller.identity
        async with state.pool.acquire() as conn:
            return await _unregister(conn, target, caller.identity)

    @mcp.tool()
    async def unregister_supervisor(identity: str) -> dict[str, Any]:
        caller = require_caller()
        async with state.pool.acquire() as conn:
            return await _unregister(conn, identity, caller.identity)

    @mcp.tool()
    async def unregister_worker(identity: str) -> dict[str, Any]:
        caller = require_caller()
        async with state.pool.acquire() as conn:
            return await _unregister(conn, identity, caller.identity)

    @mcp.tool()
    async def unregister_researcher(identity: str) -> dict[str, Any]:
        caller = require_caller()
        async with state.pool.acquire() as conn:
            return await _unregister(conn, identity, caller.identity)

    @mcp.tool()
    async def unregister_test_enforcer(identity: str) -> dict[str, Any]:
        caller = require_caller()
        async with state.pool.acquire() as conn:
            return await _unregister(conn, identity, caller.identity)

    @mcp.tool()
    async def unregister_critic(identity: str) -> dict[str, Any]:
        caller = require_caller()
        async with state.pool.acquire() as conn:
            return await _unregister(conn, identity, caller.identity)

    # ────────────────────────── tree observability ──────────────────────────

    @mcp.tool()
    async def query_tree(
        root_identity: str | None = None,
        active_only: bool = True,
    ) -> dict[str, Any]:
        """Return the agent tree rooted at `root_identity` (default: all Directors).

        active_only=True (default) includes active, blocked, and provisioning agents.
        Set active_only=False to include idle/terminal agents too.
        """
        _ = require_caller()
        return await _tree_impl(
            state.pool, root_identity=root_identity, active_only=active_only,
        )

    @mcp.resource("atc://tree")
    async def tree_resource() -> str:
        """Live agent tree as JSON. Renders in Claude via @-reference."""
        data = await _tree_impl(state.pool)
        return json.dumps(data, default=str, indent=2)

    # ────────────────────────── metrics ──────────────────────────

    @mcp.tool()
    async def record_usage(
        tokens_in: int,
        tokens_out: int,
        turns: int = 1,
    ) -> dict[str, Any]:
        """Record token usage and turn count for the calling agent.

        Updates agents row with incremented totals and current timestamp.
        """
        caller = require_caller()
        async with state.pool.acquire() as conn:
            row = await conn.fetchrow(
                """
                UPDATE agents
                   SET tokens_in_total  = tokens_in_total  + $2,
                       tokens_out_total = tokens_out_total + $3,
                       turns_total      = turns_total      + $4,
                       last_usage_at    = datetime_now()
                 WHERE identity = $1
                RETURNING identity, tokens_in_total, tokens_out_total,
                          turns_total, last_usage_at;
                """,
                caller.identity, tokens_in, tokens_out, turns,
            )
            if not row:
                raise ValueError(f"agent {caller.identity} not found")
        return dict(row)


# ─────────────────────────── background tasks ───────────────────────────


async def heartbeat_monitor(
    state: Any,
    interval_sec: int = 30,
    timeout_sec: int = 90,
) -> None:
    """No-op. Heartbeat-based silence detection has been removed.

    Liveness is now tracked via process-exit signals: the agent's Stop hook,
    the inner-shell EXIT trap in spawn-common.sh, and the tmux pane-exited
    hook in pane-exited-cleanup.sh. This function is retained so server.py
    can still import and cancel it without modification, but it does nothing.
    """
    log.info("heartbeat_monitor: disabled (liveness now via process-exit signals)")


async def gc_agents(
    state: Any,
    interval_sec: int = 3600,
    ttl_sec: int = 86400,
    silent_ttl_sec: int = 14400,
) -> None:
    """Periodic GC: hard-delete stale agent rows.

    Two sweeps per pass:
    - idle agents older than ttl_sec (explicitly unregistered, awaiting cleanup)
    - silent agents older than silent_ttl_sec (crashed without unregistering)

    Also deletes associated ephemeral_tokens. Worktrees are left intact
    (they carry their own status). Audit-logs each deletion batch.
    """
    log.info(
        "gc_agents starting (interval=%ds ttl=%ds silent_ttl=%ds)",
        interval_sec, ttl_sec, silent_ttl_sec,
    )
    while True:
        try:
            await asyncio.sleep(interval_sec)
            async with state.pool.acquire() as conn:
                idle_expired = await conn.fetch(
                    f"""
                    SELECT identity FROM agents
                     WHERE status = 'idle'
                       AND updated_at::timestamptz
                           < now() - INTERVAL '{ttl_sec} seconds'
                    """,
                )
                silent_expired = await conn.fetch(
                    f"""
                    SELECT identity FROM agents
                     WHERE status = 'silent'
                       AND updated_at::timestamptz
                           < now() - INTERVAL '{silent_ttl_sec} seconds'
                    """,
                )
                expired = idle_expired + silent_expired
                if expired:
                    identities = [r["identity"] for r in expired]
                    await conn.execute(
                        "DELETE FROM ephemeral_tokens WHERE identity = ANY($1)",
                        identities,
                    )
                    await conn.execute(
                        "DELETE FROM agents WHERE identity = ANY($1)",
                        identities,
                    )
                    idle_ids = [r["identity"] for r in idle_expired]
                    silent_ids = [r["identity"] for r in silent_expired]
                    await conn.executemany(
                        "INSERT INTO audit_log "
                        "  (actor, action, target, detail, logged_at) "
                        "VALUES ('system:gc_agents', 'gc_delete', $1, $2, datetime_now())",
                        [
                            (ident, f"idle TTL={ttl_sec}s expired")
                            for ident in idle_ids
                        ] + [
                            (ident, f"silent TTL={silent_ttl_sec}s expired")
                            for ident in silent_ids
                        ],
                    )
                    log.info(
                        "gc_agents: hard-deleted %d agent(s) (%d idle, %d silent): %s",
                        len(identities), len(idle_ids), len(silent_ids), identities,
                    )
        except asyncio.CancelledError:
            log.info("gc_agents cancelled")
            raise
        except Exception:
            log.exception("gc_agents loop error (continuing)")
