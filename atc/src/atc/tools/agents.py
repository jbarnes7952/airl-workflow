"""Phase 2 — agent lifecycle + tree observability.

Tools:
  register_director(host, arch, user, claude_account, checkouts, build_tools, max_supervisors)
  register_supervisor(identity, project)
  register_worker(identity, project, issue_ref, chunk_id='0')
  register_researcher(identity)
  register_test_enforcer(identity, worker_id, issue_ref)
  unregister_{director,supervisor,worker,researcher,test_enforcer}(identity?)
  heartbeat()
  query_tree(root_identity?, active_only=True)

Resource:
  atc://tree   — live JSON snapshot of the active agent tree.

Background task:
  heartbeat_monitor — every 30s, marks agents with heartbeat_at older than
                      90s as 'silent'.

Authorization is enforced from the bearer-token identity. Callers can only
do what their role allows; cross-role calls (e.g. a Critic trying to
register a Supervisor) are rejected.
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
        seed_filter = "AND status IN ('active','blocked','silent','silent_parent')"
        recur_filter = "AND a.status IN ('active','blocked','silent','silent_parent')"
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
) -> dict[str, Any]:
    """Core supervisor registration. UPSERT on identity so re-registering the
    same identity (after unregister left it idle) flips it back to active.
    The partial unique index `uq_active_supervisor_per_project` still rejects
    a *different* active supervisor trying to own the same project.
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
                        'active', datetime_now(), datetime_now(), datetime_now())
                ON CONFLICT (identity) DO UPDATE SET
                    project = EXCLUDED.project,
                    parent_identity = EXCLUDED.parent_identity,
                    status = 'active',
                    heartbeat_at = datetime_now(),
                    updated_at = datetime_now()
                RETURNING identity, role, project, parent_identity, status, created_at;
                """,
                identity, project, caller_identity,
            )
        except asyncpg.UniqueViolationError as exc:
            owner = await conn.fetchval(
                "SELECT identity FROM agents "
                "WHERE role='supervisor' AND project=$1 AND status='active' "
                "AND identity != $2",
                project, identity,
            )
            raise ValueError(
                f"project {project!r} already has active supervisor {owner!r}",
            ) from exc
    return dict(row)


async def _register_worker_impl(
    pool: asyncpg.Pool,
    caller_identity: str,
    identity: str,
    project: str,
    issue_ref: str,
    chunk_id: str = "0",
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
                        'active', datetime_now(), datetime_now(), datetime_now())
                ON CONFLICT (identity) DO UPDATE SET
                    project = EXCLUDED.project,
                    issue_ref = EXCLUDED.issue_ref,
                    chunk_id = EXCLUDED.chunk_id,
                    parent_identity = EXCLUDED.parent_identity,
                    status = 'active',
                    heartbeat_at = datetime_now(),
                    updated_at = datetime_now()
                RETURNING identity, role, project, issue_ref, chunk_id,
                          parent_identity, status, created_at;
                """,
                identity, project, issue_ref, chunk_id, caller_identity,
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
                    'active', datetime_now(), datetime_now(), datetime_now())
            ON CONFLICT (identity) DO UPDATE SET
                parent_identity = EXCLUDED.parent_identity,
                status = 'active',
                heartbeat_at = datetime_now(),
                updated_at = datetime_now()
            RETURNING identity, role, parent_identity, status, created_at;
            """,
            identity, caller_identity,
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
    async def register_supervisor(identity: str, project: str) -> dict[str, Any]:
        """Spawn a Supervisor registration under the calling Director.

        UPSERTs on identity — re-registering the same identity (after
        unregister left it idle) flips it back to active. Fails if a
        *different* active Supervisor already exists for this project
        (enforced by `uq_active_supervisor_per_project`). Fails if caller
        isn't a Director, or identity doesn't look like a supervisor identity.
        """
        caller = require_caller(role="director")
        return await _register_supervisor_impl(
            state.pool, caller.identity, identity, project,
        )

    @mcp.tool()
    async def register_worker(
        identity: str,
        project: str,
        issue_ref: str,
        chunk_id: str = "0",
    ) -> dict[str, Any]:
        """Spawn a Worker under the calling Supervisor.

        UPSERTs on identity. Fails if a *different* active Worker owns the
        same (issue_ref, chunk_id). Caller's project must match the
        requested project.
        """
        caller = require_caller(role="supervisor")
        return await _register_worker_impl(
            state.pool, caller.identity, identity, project, issue_ref, chunk_id,
        )

    @mcp.tool()
    async def register_researcher(identity: str) -> dict[str, Any]:
        """Spawn a Researcher under the calling Director. Ephemeral role."""
        caller = require_caller(role="director")
        return await _register_researcher_impl(
            state.pool, caller.identity, identity,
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

    # ────────────────────────── heartbeat ──────────────────────────

    @mcp.tool()
    async def heartbeat() -> dict[str, Any]:
        """Mark the calling agent as alive. Call every ~30s.

        If the agent was 'silent' or 'silent_parent', it flips back to
        'active'. If no agents row exists, raises — the caller should
        register first.
        """
        caller = require_caller()
        async with state.pool.acquire() as conn:
            row = await conn.fetchrow(
                """
                UPDATE agents
                   SET heartbeat_at = datetime_now(),
                       updated_at   = datetime_now(),
                       status = CASE
                                  WHEN status IN ('silent','silent_parent') THEN 'active'
                                  ELSE status
                                END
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

    # ────────────────────────── tree observability ──────────────────────────

    @mcp.tool()
    async def query_tree(
        root_identity: str | None = None,
        active_only: bool = True,
    ) -> dict[str, Any]:
        """Return the agent tree rooted at `root_identity` (default: all Directors).

        Set `active_only=False` to include idle/terminal agents too.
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


# ─────────────────────────── background task ───────────────────────────


async def heartbeat_monitor(
    state: Any,
    interval_sec: int = 30,
    timeout_sec: int = 90,
) -> None:
    """Periodic task: mark agents whose heartbeat is stale as 'silent'.

    Runs as an asyncio task launched from server.py's lifespan. Failures
    inside one pass are logged; the loop continues.
    """
    log.info(
        "heartbeat_monitor starting (interval=%ds timeout=%ds)",
        interval_sec, timeout_sec,
    )
    while True:
        try:
            await asyncio.sleep(interval_sec)
            async with state.pool.acquire() as conn:
                result = await conn.execute(
                    f"""
                    UPDATE agents
                       SET status = 'silent', updated_at = datetime_now()
                     WHERE status = 'active'
                       AND heartbeat_at IS NOT NULL
                       AND heartbeat_at::timestamptz
                           < now() - INTERVAL '{timeout_sec} seconds'
                    """,
                )
                # result looks like "UPDATE 0" / "UPDATE 2"
                if not result.endswith(" 0"):
                    log.info("heartbeat_monitor: %s", result)
        except asyncio.CancelledError:
            log.info("heartbeat_monitor cancelled")
            raise
        except Exception:
            log.exception("heartbeat_monitor loop error (continuing)")


async def gc_agents(
    state: Any,
    interval_sec: int = 3600,
    ttl_sec: int = 86400,
) -> None:
    """Periodic GC: hard-delete idle agent rows older than ttl_sec.

    Also deletes associated ephemeral_tokens. Worktrees are left intact
    (they carry their own status). Audit-logs each deletion batch.
    """
    log.info(
        "gc_agents starting (interval=%ds ttl=%ds)",
        interval_sec, ttl_sec,
    )
    while True:
        try:
            await asyncio.sleep(interval_sec)
            async with state.pool.acquire() as conn:
                expired = await conn.fetch(
                    f"""
                    SELECT identity FROM agents
                     WHERE status = 'idle'
                       AND updated_at::timestamptz
                           < now() - INTERVAL '{ttl_sec} seconds'
                    """,
                )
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
                    await conn.executemany(
                        "INSERT INTO audit_log "
                        "  (actor, action, target, detail, logged_at) "
                        "VALUES ('system:gc_agents', 'gc_delete', $1, $2, datetime_now())",
                        [
                            (ident, f"idle TTL={ttl_sec}s expired")
                            for ident in identities
                        ],
                    )
                    log.info(
                        "gc_agents: hard-deleted %d idle agent(s): %s",
                        len(identities), identities,
                    )
        except asyncio.CancelledError:
            log.info("gc_agents cancelled")
            raise
        except Exception:
            log.exception("gc_agents loop error (continuing)")
