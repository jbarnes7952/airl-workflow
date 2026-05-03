"""Phase 3 — Overseer coordination layer.

Tools:
  register_overseer(host?, user?)                                — idempotent Overseer presence
  register_with_overseer()                                       — Director handshake; returns overseer identity or null
  submit_escalation(type, subject, body, context_refs?)          — Director/Supervisor → inbox
  resolve_escalation(message_id, resolution, acknowledge=False)  — Overseer acts
  query_escalations_inbox(status='pending', limit=50)            — Overseer reads
  broadcast(message_type, payload?, target_role?)                — Overseer fan-out
  fetch_broadcasts()                                             — subscriber pulls new broadcasts

Resources:
  atc://overseer/inbox   — live pending inbox (JSON)
  atc://broadcasts       — last 50 broadcasts (JSON)

Bearer token encodes role; the middleware already validates it. Tool bodies
use require_caller(role=...) to enforce who can call what.
"""

from __future__ import annotations

import json
import logging
import uuid
from typing import Any

from mcp.server.fastmcp import FastMCP

from atc.context import require_caller

log = logging.getLogger("atc.tools.overseer")

_ESCALATION_TYPES = frozenset({"escalation", "question", "status", "fyi"})


def register_tools(mcp: FastMCP, state: Any) -> None:
    """Attach Phase 3 tools to the given FastMCP instance."""

    # ──────────────────── overseer registration ────────────────────

    @mcp.tool()
    async def register_overseer(
        host: str | None = None,
        user: str | None = None,
    ) -> dict[str, Any]:
        """Register (or refresh) the calling Overseer's presence. Idempotent.

        Identity comes from the bearer token — can't be spoofed. `host` and
        `user` are recorded as capabilities for UI display. One Overseer can
        be active per operator; additional Overseer identities are allowed
        (the schema doesn't cap them) but conventionally there's one.
        """
        caller = require_caller(role="overseer")
        caps = {"host": host, "user": user}
        async with state.pool.acquire() as conn:
            row = await conn.fetchrow(
                """
                INSERT INTO agents (identity, user_id, role, host, capabilities,
                                    status, heartbeat_at, created_at, updated_at)
                VALUES ($1, 'default', 'overseer', $2, $3::jsonb,
                        'active', datetime_now(), datetime_now(), datetime_now())
                ON CONFLICT (identity) DO UPDATE SET
                    host = EXCLUDED.host,
                    capabilities = EXCLUDED.capabilities,
                    status = 'active',
                    heartbeat_at = datetime_now(),
                    updated_at = datetime_now()
                RETURNING identity, role, status, heartbeat_at, created_at, updated_at;
                """,
                caller.identity, host or "", json.dumps(caps),
            )
        return dict(row)

    # ──────────────────── director handshake ────────────────────

    @mcp.tool()
    async def register_with_overseer() -> dict[str, Any]:
        """Director-side handshake at startup.

        Discovers the active Overseer and persists the relationship by
        writing `parent_identity` on the Director's agents row. Returns
        `{director, overseer, mode}` — `mode='standalone'` when no
        Overseer is active. In standalone mode the Director's
        parent_identity is cleared so a stale link from a prior Overseer
        doesn't linger.
        """
        caller = require_caller(role="director")
        async with state.pool.acquire() as conn:
            async with conn.transaction():
                overseer_id = await conn.fetchval(
                    "SELECT identity FROM agents "
                    "WHERE role='overseer' AND status='active' "
                    "ORDER BY created_at DESC LIMIT 1",
                )
                await conn.execute(
                    "UPDATE agents SET parent_identity = $1, "
                    "                  updated_at      = datetime_now() "
                    " WHERE identity = $2",
                    overseer_id, caller.identity,
                )
        return {
            "director": caller.identity,
            "overseer": overseer_id,
            "mode": "networked" if overseer_id else "standalone",
        }

    # ──────────────────── adopt director ────────────────────

    @mcp.tool()
    async def adopt_director(identity: str) -> dict[str, Any]:
        """Overseer retroactively sets parent_identity on a Director row.

        Use when a Director registered before the Overseer was active
        and therefore has a null parent_identity. Safe to call multiple
        times — idempotent on the same identity.
        """
        caller = require_caller(role="overseer")
        async with state.pool.acquire() as conn:
            row = await conn.fetchrow(
                "UPDATE agents "
                "   SET parent_identity = $1, updated_at = datetime_now() "
                " WHERE identity = $2 AND role = 'director' "
                "RETURNING identity, role, parent_identity, status",
                caller.identity, identity,
            )
        if row is None:
            raise ValueError(
                f"no director with identity {identity!r}",
            )
        return dict(row)

    # ──────────────────── force clean agent ────────────────────

    @mcp.tool()
    async def force_clean_agent(
        identity: str,
        worktree_status: str = "abandoned",
    ) -> dict[str, Any]:
        """Overseer force-sets any agent to idle, bypassing the parent-chain check.

        Also sets all that agent's worktrees to `worktree_status`
        (valid: 'merged' | 'abandoned'). Revokes ephemeral tokens and
        audit-logs the action.

        Use when a supervisor/worker row is stale (parent crashed/unregistered)
        and normal unregister is blocked by the parent-chain permission check.
        """
        caller = require_caller(role="overseer")
        if worktree_status not in ("merged", "abandoned"):
            raise ValueError(
                f"worktree_status must be 'merged' or 'abandoned', got {worktree_status!r}"
            )
        async with state.pool.acquire() as conn:
            agent_row = await conn.fetchrow(
                "UPDATE agents SET status='idle', updated_at=datetime_now() "
                "WHERE identity=$1 RETURNING identity, role, status, updated_at;",
                identity,
            )
            if agent_row is None:
                raise ValueError(f"no agent with identity {identity!r}")
            worktree_rows = await conn.fetch(
                "UPDATE worktrees SET status=$2, updated_at=datetime_now() "
                "WHERE worker_id=$1 AND status NOT IN ('merged','abandoned') "
                "RETURNING name, status;",
                identity, worktree_status,
            )
            await conn.execute(
                "UPDATE ephemeral_tokens SET revoked_at=datetime_now() "
                "WHERE identity=$1 AND revoked_at IS NULL;",
                identity,
            )
            await conn.execute(
                "INSERT INTO audit_log (actor, action, target, detail, logged_at) "
                "VALUES ($1, 'force_clean_agent', $2, $3, datetime_now());",
                caller.identity, identity,
                f"worktree_status={worktree_status}, "
                f"worktrees_updated={len(worktree_rows)}",
            )
        return {
            "agent": dict(agent_row),
            "worktrees_updated": [dict(r) for r in worktree_rows],
        }


    # ──────────────────── escalation inbox ────────────────────

    @mcp.tool()
    async def submit_escalation(
        type: str,
        subject: str,
        body: str,
        context_refs: dict[str, Any] | None = None,
    ) -> dict[str, Any]:
        """Send a message up to the Overseer's inbox.

        Allowed types: escalation | question | status | fyi.
        `context_refs` is an arbitrary JSON blob for handy back-pointers
        (e.g. {"issue_ref": "AIRL-87", "project": "AIRL", "worker_id": ...}).
        Message is stored pending; the operator resolves it via
        `resolve_escalation`.
        """
        caller = require_caller()
        if caller.role not in ("director", "supervisor"):
            raise PermissionError(
                f"role {caller.role!r} cannot submit escalations",
            )
        if type not in _ESCALATION_TYPES:
            raise ValueError(
                f"invalid type {type!r}; must be one of {sorted(_ESCALATION_TYPES)}",
            )
        message_id = str(uuid.uuid4())
        async with state.pool.acquire() as conn:
            overseer_id = await conn.fetchval(
                "SELECT identity FROM agents "
                "WHERE role='overseer' AND status='active' "
                "ORDER BY created_at DESC LIMIT 1",
            )
            row = await conn.fetchrow(
                """
                INSERT INTO overseer_inbox
                    (message_id, from_identity, overseer_identity,
                     message_type, subject, body, context_refs,
                     status, created_at)
                VALUES ($1, $2, $3, $4, $5, $6, $7::jsonb, 'pending', datetime_now())
                RETURNING message_id, status, created_at;
                """,
                message_id, caller.identity, overseer_id, type, subject, body,
                json.dumps(context_refs or {}),
            )
        result = dict(row)
        result["overseer_delivered"] = overseer_id is not None
        return result

    @mcp.tool()
    async def resolve_escalation(
        message_id: str,
        resolution: str = "",
        acknowledge: bool = False,
    ) -> dict[str, Any]:
        """Overseer resolves (or just acknowledges) an inbox message.

        `acknowledge=True` flips status to 'acknowledged' without closing —
        useful when the operator has seen it but needs to take action later.
        """
        caller = require_caller(role="overseer")
        async with state.pool.acquire() as conn:
            if acknowledge:
                row = await conn.fetchrow(
                    """
                    UPDATE overseer_inbox
                       SET status = 'acknowledged',
                           acknowledged_at = datetime_now()
                     WHERE message_id = $1
                    RETURNING message_id, status, acknowledged_at;
                    """,
                    message_id,
                )
            else:
                row = await conn.fetchrow(
                    """
                    UPDATE overseer_inbox
                       SET status = 'resolved',
                           resolution = $2,
                           resolved_by = $3,
                           resolved_at = datetime_now()
                     WHERE message_id = $1
                    RETURNING message_id, status, resolution, resolved_at;
                    """,
                    message_id, resolution, caller.identity,
                )
            if row is None:
                raise ValueError(f"no message with id {message_id!r}")
        return dict(row)

    @mcp.tool()
    async def query_escalations_inbox(
        status: str = "pending",
        limit: int = 50,
    ) -> dict[str, Any]:
        """Overseer views the inbox. `status='all'` includes every state."""
        require_caller(role="overseer")
        async with state.pool.acquire() as conn:
            if status == "all":
                rows = await conn.fetch(
                    "SELECT * FROM overseer_inbox "
                    "ORDER BY created_at DESC LIMIT $1",
                    limit,
                )
            else:
                rows = await conn.fetch(
                    "SELECT * FROM overseer_inbox WHERE status = $1 "
                    "ORDER BY created_at DESC LIMIT $2",
                    status, limit,
                )
        return {"messages": [dict(r) for r in rows], "count": len(rows)}

    # ──────────────────── broadcasts ────────────────────

    @mcp.tool()
    async def broadcast(
        message_type: str,
        payload: dict[str, Any] | None = None,
        target_role: str | None = None,
    ) -> dict[str, Any]:
        """Overseer announces a message to all subscribers.

        Common message_types: 'pause', 'resume', 'merge_freeze', 'shutdown',
        'info'. `target_role` narrows delivery (e.g. only Directors).
        """
        caller = require_caller(role="overseer")
        async with state.pool.acquire() as conn:
            row = await conn.fetchrow(
                """
                INSERT INTO broadcasts
                    (from_identity, message_type, payload, target_role, created_at)
                VALUES ($1, $2, $3::jsonb, $4, datetime_now())
                RETURNING id, from_identity, message_type, target_role, created_at;
                """,
                caller.identity, message_type, json.dumps(payload or {}),
                target_role,
            )
        return dict(row)

    @mcp.tool()
    async def fetch_broadcasts() -> dict[str, Any]:
        """Pull broadcasts newer than my last-seen cursor. Advances the cursor."""
        caller = require_caller()
        async with state.pool.acquire() as conn:
            last_seen = await conn.fetchval(
                "SELECT last_broadcast_seen FROM agents WHERE identity = $1",
                caller.identity,
            )
            if last_seen is None:
                raise ValueError(
                    f"{caller.identity!r} is not registered; "
                    f"register_{caller.role} first",
                )
            rows = await conn.fetch(
                """
                SELECT id, from_identity, message_type, payload, target_role, created_at
                  FROM broadcasts
                 WHERE id > $1
                   AND (target_role IS NULL OR target_role = $2)
                 ORDER BY id ASC
                """,
                last_seen, caller.role,
            )
            messages = [dict(r) for r in rows]
            if rows:
                new_last = rows[-1]["id"]
                await conn.execute(
                    "UPDATE agents "
                    "SET last_broadcast_seen = $1, updated_at = datetime_now() "
                    "WHERE identity = $2",
                    new_last, caller.identity,
                )
        return {"messages": messages, "count": len(messages)}

    # ──────────────────── resources ────────────────────

    @mcp.resource("atc://overseer/inbox")
    async def inbox_resource() -> str:
        """Pending inbox messages as JSON. Readable by any authenticated client,
        but practically used by the Overseer's Claude-session frontend."""
        async with state.pool.acquire() as conn:
            rows = await conn.fetch(
                "SELECT * FROM overseer_inbox WHERE status='pending' "
                "ORDER BY created_at DESC",
            )
        return json.dumps(
            {"messages": [dict(r) for r in rows], "count": len(rows)},
            default=str, indent=2,
        )

    @mcp.resource("atc://broadcasts")
    async def broadcasts_resource() -> str:
        """Last 50 broadcasts as JSON."""
        async with state.pool.acquire() as conn:
            rows = await conn.fetch(
                "SELECT * FROM broadcasts ORDER BY id DESC LIMIT 50",
            )
        return json.dumps(
            {"broadcasts": [dict(r) for r in rows], "count": len(rows)},
            default=str, indent=2,
        )
