"""Deployer-sidecar MCP tools.

Six tools exposed by this module:

  request_deploy(targets, reason)   — role: director
      Queue a deploy. Idempotent: an identical pending row dedups to
      that row rather than inserting a duplicate. Default targets is
      the full atc stack when `None`/omitted.
  query_deploys(status, limit)      — role: director
      Read deploy_requests newest-first, optional status filter.
  deploy_claim()                    — role: deployer
      Atomically claim the oldest pending row and flip it to running.
  deploy_complete(id, exit_code, log_excerpt) — role: deployer
      Settle a running row to completed (exit=0) or failed (exit!=0).
  register_deployer()               — role: deployer
      UPSERT the caller's agents row so it shows in query_tree.
  unregister_deployer(identity)     — role: deployer
      Mark a deployer agents row as inactive.

Module-level `_*_impl` helpers (`_request_deploy_impl`, `_query_deploys_impl`,
`_deploy_claim_impl`, `_deploy_complete_impl`) exist so DB-backed tests can
exercise the SQL without standing up FastMCP + auth. `_deploy_claim_impl`
additionally accepts an optional `conn` argument so the concurrency test can
hold a transaction open on one connection while asking for a second claim
on another — the second call must see None due to FOR UPDATE SKIP LOCKED.

See `docs/specs/2026-04-18-deployer-sidecar.md` for the design and the
interaction with merge_approved auto-deploys (owned by W3).
"""

from __future__ import annotations

import json
import logging
from typing import Any

import asyncpg
from mcp.server.fastmcp import FastMCP

from atc.context import require_caller

log = logging.getLogger("atc.tools.deploy")

# Cap persisted log excerpts so a berserk build can't blow up the table.
# The spec asks for the last 8KB; we truncate in the impl, never in SQL.
_LOG_EXCERPT_MAX = 8192

_DEPLOY_COLUMNS = (
    "id, targets, reason, status, requested_by, claimed_by, "
    "claimed_at, completed_at, exit_code, log_excerpt, created_at"
)


# ────────────────────────── helpers ──────────────────────────


def _normalize_targets(targets: list[str]) -> list[str]:
    """Sorted + deduplicated for stable dedup lookups.

    We canonicalize the array here so callers can pass any permutation and
    still hit the pending-row dedup check. Also defends against accidental
    duplicates in the input.
    """
    if not isinstance(targets, list):
        raise ValueError(f"targets must be a list, got {type(targets).__name__}")
    if not targets:
        raise ValueError("targets must be non-empty")
    for t in targets:
        if not isinstance(t, str) or not t:
            raise ValueError(f"targets must be non-empty strings, got {t!r}")
    return sorted(set(targets))


async def _audit(
    conn: asyncpg.Connection,
    actor: str,
    action: str,
    target: str,
    detail: dict[str, Any] | None = None,
) -> None:
    await conn.execute(
        "INSERT INTO audit_log (actor, action, target, detail, logged_at) "
        "VALUES ($1, $2, $3, $4::jsonb, datetime_now())",
        actor, action, target,
        json.dumps(detail) if detail is not None else None,
    )


# ────────────────────────── impls ──────────────────────────


async def _request_deploy_impl(
    pool: asyncpg.Pool,
    caller_identity: str,
    *,
    targets: list[str],
    reason: str = "manual",
) -> dict[str, Any]:
    """Insert a pending deploy_requests row, or return the existing pending
    row if one with identical normalized targets already exists.

    Returns the full row as a dict with an extra `dedup` bool: True when
    an equivalent pending row was found and no new row was written; False
    when we inserted a new row. Non-pending rows (running / completed /
    failed) never participate in dedup — once a deploy has started,
    identical targets should enqueue afresh.

    Writes an audit_log entry regardless of outcome so deploy requests
    are always traceable.
    """
    if not isinstance(reason, str) or not reason:
        raise ValueError("reason must be a non-empty string")
    sorted_targets = _normalize_targets(targets)

    async with pool.acquire() as conn:
        async with conn.transaction():
            # Since new rows always store the sorted+deduped form, a direct
            # array equality against the normalized input is sufficient.
            existing = await conn.fetchrow(
                f"""
                SELECT {_DEPLOY_COLUMNS}
                  FROM deploy_requests
                 WHERE status = 'pending'
                   AND targets = $1::text[]
              ORDER BY id ASC
                 LIMIT 1
                """,
                sorted_targets,
            )
            if existing is not None:
                await _audit(
                    conn, caller_identity, "request_deploy_dedup",
                    str(existing["id"]),
                    {
                        "targets": sorted_targets,
                        "reason": reason,
                        "existing_id": existing["id"],
                    },
                )
                return {
                    **dict(existing),
                    "targets": list(existing["targets"]),
                    "dedup": True,
                }

            row = await conn.fetchrow(
                f"""
                INSERT INTO deploy_requests
                    (targets, reason, status, requested_by, created_at)
                VALUES ($1::text[], $2, 'pending', $3, datetime_now())
                RETURNING {_DEPLOY_COLUMNS};
                """,
                sorted_targets, reason, caller_identity,
            )
            await _audit(
                conn, caller_identity, "request_deploy", str(row["id"]),
                {"targets": sorted_targets, "reason": reason},
            )

    return {**dict(row), "targets": list(row["targets"]), "dedup": False}


async def _query_deploys_impl(
    pool: asyncpg.Pool,
    *,
    status: str = "all",
    limit: int = 20,
) -> dict[str, Any]:
    """List deploy_requests rows, newest-first. `status='all'` drops the
    filter; otherwise must be one of pending/running/completed/failed."""
    if limit <= 0 or limit > 10_000:
        raise ValueError(f"limit must be in [1, 10000], got {limit}")
    valid_filters = {"all", "pending", "running", "completed", "failed"}
    if status not in valid_filters:
        raise ValueError(
            f"status must be one of {sorted(valid_filters)}, got {status!r}",
        )

    args: list[Any] = []
    where_sql = ""
    if status != "all":
        args.append(status)
        where_sql = "WHERE status = $1"
    args.append(limit)
    sql = (
        f"SELECT {_DEPLOY_COLUMNS} "
        f"  FROM deploy_requests "
        f"  {where_sql} "
        f"ORDER BY id DESC LIMIT ${len(args)}"
    )
    async with pool.acquire() as conn:
        rows = await conn.fetch(sql, *args)
    return {
        "rows": [
            {**dict(r), "targets": list(r["targets"])} for r in rows
        ],
        "count": len(rows),
    }


async def _deploy_claim_impl(
    pool: asyncpg.Pool | None,
    caller_identity: str,
    *,
    conn: asyncpg.Connection | None = None,
) -> dict[str, Any] | None:
    """Atomically claim the oldest pending row and flip it to running.

    Uses `FOR UPDATE SKIP LOCKED` inside a transaction so concurrent
    claimants don't block each other — if the candidate row is held by
    another transaction, this call returns None, leaving the caller to
    poll again later.

    When `conn` is provided the caller owns the transaction; this is
    used by the SKIP LOCKED test so we can hold a row lock on one
    connection while verifying a second connection sees None. When
    `conn` is None, we acquire a fresh connection from `pool`.

    Returns the updated row dict (status='running') or None when nothing
    is claimable. Audits on successful claim only.
    """
    if conn is not None:
        return await _deploy_claim_with_conn(conn, caller_identity)
    if pool is None:
        raise ValueError("either pool or conn must be provided")
    async with pool.acquire() as owned:
        return await _deploy_claim_with_conn(owned, caller_identity)


async def _deploy_claim_with_conn(
    conn: asyncpg.Connection,
    caller_identity: str,
) -> dict[str, Any] | None:
    async with conn.transaction():
        candidate = await conn.fetchrow(
            """
            SELECT id
              FROM deploy_requests
             WHERE status = 'pending'
          ORDER BY id ASC
             LIMIT 1
             FOR UPDATE SKIP LOCKED
            """,
        )
        if candidate is None:
            return None
        row = await conn.fetchrow(
            f"""
            UPDATE deploy_requests
               SET status = 'running',
                   claimed_by = $2,
                   claimed_at = datetime_now()
             WHERE id = $1
         RETURNING {_DEPLOY_COLUMNS};
            """,
            candidate["id"], caller_identity,
        )
        await _audit(
            conn, caller_identity, "deploy_claim", str(row["id"]),
            {"targets": list(row["targets"]), "reason": row["reason"]},
        )
    return {**dict(row), "targets": list(row["targets"])}


async def _deploy_complete_impl(
    pool: asyncpg.Pool,
    caller_identity: str,
    *,
    id: int,
    exit_code: int,
    log_excerpt: str,
) -> dict[str, Any]:
    """Settle a running row claimed by this caller.

    `exit_code == 0` → status='completed'; anything else → 'failed'.
    Writes completed_at, exit_code, log_excerpt (tail-truncated to 8 KB).

    Preconditions:
      • row exists
      • status is currently 'running' (no double-completes, no finishing
        a pending row)
      • claimed_by equals the caller — the deployer that started the job
        must be the one to finish it. Stops one deployer from stomping
        another's in-flight work.
    """
    if not isinstance(log_excerpt, str):
        raise ValueError(
            f"log_excerpt must be a string, got {type(log_excerpt).__name__}",
        )
    if not isinstance(exit_code, int):
        raise ValueError(
            f"exit_code must be an int, got {type(exit_code).__name__}",
        )
    truncated = log_excerpt[-_LOG_EXCERPT_MAX:]
    new_status = "completed" if exit_code == 0 else "failed"

    async with pool.acquire() as conn:
        async with conn.transaction():
            existing = await conn.fetchrow(
                "SELECT status, claimed_by FROM deploy_requests WHERE id = $1",
                id,
            )
            if existing is None:
                raise ValueError(f"no deploy_request row with id={id}")
            if existing["status"] != "running":
                raise ValueError(
                    f"deploy_request {id} is not completable "
                    f"(current status={existing['status']!r}, need 'running')",
                )
            if existing["claimed_by"] != caller_identity:
                raise ValueError(
                    f"deploy_request {id} was claimed by "
                    f"{existing['claimed_by']!r}, not {caller_identity!r}; "
                    f"only the claimant may complete it",
                )

            row = await conn.fetchrow(
                f"""
                UPDATE deploy_requests
                   SET status = $2,
                       exit_code = $3,
                       log_excerpt = $4,
                       completed_at = datetime_now()
                 WHERE id = $1
             RETURNING {_DEPLOY_COLUMNS};
                """,
                id, new_status, exit_code, truncated,
            )
            await _audit(
                conn, caller_identity, "deploy_complete", str(id),
                {
                    "exit_code": exit_code,
                    "new_status": new_status,
                    "log_bytes": len(truncated),
                },
            )
    return {**dict(row), "targets": list(row["targets"])}


# ────────────────────────── register_tools ──────────────────────────


def register_tools(mcp: FastMCP, state: Any) -> None:
    """Attach the six deploy_* tools to the FastMCP instance."""

    @mcp.tool()
    async def request_deploy(
        targets: list[str] | None = None,
        reason: str = "manual",
    ) -> dict[str, Any]:
        """Director queues a rebuild of the listed compose services.

        `targets=None` (the default) expands to the full atc stack:
        ['atc', 'atc-overseer', 'atc-dashboard', 'atc-deployer']. Any
        permutation dedups to the same normalized form, so calling
        twice with `['atc','atc-overseer']` and `['atc-overseer','atc']`
        produces one pending row, not two.

        Returns the row dict with an extra `dedup` key — True when an
        equivalent pending row already existed.
        """
        caller = require_caller(role="director")
        if targets is None:
            targets = ["atc", "atc-overseer", "atc-dashboard", "atc-deployer"]
        log.info(
            "request_deploy: director=%s targets=%s reason=%s",
            caller.identity, targets, reason,
        )
        return await _request_deploy_impl(
            state.pool, caller.identity, targets=targets, reason=reason,
        )

    @mcp.tool()
    async def query_deploys(
        status: str = "all",
        limit: int = 20,
    ) -> dict[str, Any]:
        """List deploy_requests rows newest-first.

        `status='all'` drops the filter; otherwise one of
        'pending' | 'running' | 'completed' | 'failed'. `limit` in
        [1, 10000].
        """
        require_caller(role="director")
        return await _query_deploys_impl(
            state.pool, status=status, limit=limit,
        )

    @mcp.tool()
    async def deploy_claim() -> dict[str, Any] | None:
        """Deployer atomically claims the oldest pending deploy row.

        Uses FOR UPDATE SKIP LOCKED, so concurrent claimants don't
        block each other. Returns the claimed row (status='running')
        or None when nothing is pending.
        """
        caller = require_caller(role="deployer")
        return await _deploy_claim_impl(state.pool, caller.identity)

    @mcp.tool()
    async def deploy_complete(
        id: int,
        exit_code: int,
        log_excerpt: str,
    ) -> dict[str, Any]:
        """Deployer records the outcome of a claimed deploy.

        exit_code=0 → completed; anything else → failed. log_excerpt
        is tail-truncated to 8 KB. Must be the same deployer identity
        that previously claimed the row.
        """
        caller = require_caller(role="deployer")
        return await _deploy_complete_impl(
            state.pool, caller.identity,
            id=id, exit_code=exit_code, log_excerpt=log_excerpt,
        )

    @mcp.tool()
    async def register_deployer() -> dict[str, Any]:
        """UPSERT the calling deployer's agents row.

        Identity comes from the bearer token — it cannot be spoofed.
        Idempotent: re-registering the same identity flips status
        back to 'active' and bumps heartbeat_at / updated_at.
        """
        caller = require_caller(role="deployer")
        async with state.pool.acquire() as conn:
            row = await conn.fetchrow(
                """
                INSERT INTO agents (identity, user_id, role, status,
                                    heartbeat_at, created_at, updated_at)
                VALUES ($1, 'default', 'deployer', 'active',
                        datetime_now(), datetime_now(), datetime_now())
                ON CONFLICT (identity) DO UPDATE SET
                    status = 'active',
                    heartbeat_at = datetime_now(),
                    updated_at = datetime_now()
                RETURNING identity, role, status, heartbeat_at,
                          created_at, updated_at;
                """,
                caller.identity,
            )
        return dict(row)

    @mcp.tool()
    async def unregister_deployer(identity: str) -> dict[str, Any]:
        """Mark a deployer's agents row as idle.

        Intentionally narrow: only flips rows whose role is already
        'deployer', so a deployer's bearer cannot be used to silence
        a Director or Worker via an identity collision.
        """
        require_caller(role="deployer")
        async with state.pool.acquire() as conn:
            row = await conn.fetchrow(
                """
                UPDATE agents
                   SET status = 'idle',
                       updated_at = datetime_now()
                 WHERE identity = $1 AND role = 'deployer'
             RETURNING identity, role, status, updated_at;
                """,
                identity,
            )
            if row is None:
                raise ValueError(
                    f"no deployer agents row with identity {identity!r}",
                )
        return dict(row)
