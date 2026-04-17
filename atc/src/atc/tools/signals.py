"""Phase 5 — event signaling via long-poll.

Tools:
  signal_event(to_identity, event_type, payload?)          — enqueue an event
  wait_for_event(timeout_sec=300, event_types?)            — long-poll receive
  ack_event(event_id)                                      — mark consumed
  query_events(role='recipient', status?, limit=50)        — observe history

Replaces the v1 `SendMessage` primitive. signal_event is fire-and-forget on
the sender side; wait_for_event blocks for up to `timeout_sec` (capped at
600) polling the `agent_events` table once per second. On hit the event
flips `pending → delivered` atomically via UPDATE...RETURNING so two
concurrent waiters can't both claim the same row.

Every tool here is available to any authenticated caller — the auth rule is
*implicit in the shape of the query*: you can only wait_for_event() on
events targeting your own identity (caller.identity is the recipient), you
can only ack_event() events where to_identity=caller.identity, and
signal_event() records from_identity=caller.identity so sender-side history
is always truthful.
"""

from __future__ import annotations

import asyncio
import json
import logging
import uuid
from typing import Any

from mcp.server.fastmcp import FastMCP

from atc.context import require_caller

log = logging.getLogger("atc.tools.signals")

# Server-side upper bound on long-poll duration. Prevents a pathological
# client from parking a connection for hours.
_MAX_TIMEOUT_SEC = 600

# Poll interval for the long-poll loop. One second is a reasonable tradeoff
# between responsiveness and DB load; events within the same process will
# surface within ~1s of being enqueued.
_POLL_INTERVAL_SEC = 1


def register_tools(mcp: FastMCP, state: Any) -> None:
    """Attach Phase 5 tools to the given FastMCP instance."""

    # ──────────────────── signal_event ────────────────────

    @mcp.tool()
    async def signal_event(
        to_identity: str,
        event_type: str,
        payload: dict[str, Any] | None = None,
    ) -> dict[str, Any]:
        """Enqueue an event for `to_identity` to receive via wait_for_event.

        Any authenticated caller may signal any registered agent. The
        recipient is looked up first so a bad identity fails fast with a
        ValueError instead of a FK violation buried in asyncpg internals.
        Payload is a free-form JSON blob — validation is up to the two
        agents communicating.
        """
        caller = require_caller()
        event_id = str(uuid.uuid4())

        async with state.pool.acquire() as conn:
            exists = await conn.fetchval(
                "SELECT 1 FROM agents WHERE identity = $1",
                to_identity,
            )
            if not exists:
                raise ValueError(
                    f"no agent with identity {to_identity!r}",
                )
            row = await conn.fetchrow(
                """
                INSERT INTO agent_events
                    (event_id, from_identity, to_identity, event_type,
                     payload, status, created_at)
                VALUES ($1, $2, $3, $4, $5::jsonb, 'pending', datetime_now())
                RETURNING event_id, to_identity, event_type, status, created_at;
                """,
                event_id, caller.identity, to_identity, event_type,
                json.dumps(payload or {}),
            )
        return dict(row)

    # ──────────────────── wait_for_event ────────────────────

    @mcp.tool()
    async def wait_for_event(
        timeout_sec: int = 300,
        event_types: list[str] | None = None,
    ) -> dict[str, Any]:
        """Block until a pending event targeting the caller arrives.

        Loops at 1s intervals up to `timeout_sec` (clamped to
        _MAX_TIMEOUT_SEC). When a matching row is found it's atomically
        flipped `pending → delivered` via UPDATE...RETURNING so concurrent
        waiters (should they exist) can't double-deliver.

        `event_types`, when provided, filters by event_type via
        `= ANY($2::text[])`. When None, no filter is applied and the first
        pending event wins.

        On timeout returns `{event: null, timed_out: true, waited_sec: N}`;
        on hit returns `{event: {…}, timed_out: false, waited_sec: N}`.
        """
        caller = require_caller()
        if timeout_sec < 0:
            raise ValueError(f"timeout_sec must be >= 0, got {timeout_sec}")
        effective_timeout = min(timeout_sec, _MAX_TIMEOUT_SEC)

        # Two query shapes — with and without the event_type filter.
        # Keeping them separate is clearer than a CASE expression and
        # lets asyncpg prepare each once.
        select_any = """
            SELECT event_id FROM agent_events
             WHERE to_identity = $1 AND status = 'pending'
             ORDER BY created_at ASC
             LIMIT 1
        """
        select_filtered = """
            SELECT event_id FROM agent_events
             WHERE to_identity = $1 AND status = 'pending'
               AND event_type = ANY($2::text[])
             ORDER BY created_at ASC
             LIMIT 1
        """
        claim_sql = """
            UPDATE agent_events
               SET status = 'delivered',
                   delivered_at = datetime_now()
             WHERE event_id = $1 AND status = 'pending'
            RETURNING event_id, from_identity, to_identity, event_type,
                      payload, status, created_at, delivered_at, consumed_at;
        """

        waited = 0
        # +1 so that timeout_sec=0 still gets one check (useful in tests)
        # and timeout_sec=N gets N+1 checks spaced roughly 1s apart.
        for _ in range(effective_timeout + 1):
            async with state.pool.acquire() as conn:
                if event_types:
                    candidate = await conn.fetchval(
                        select_filtered, caller.identity, list(event_types),
                    )
                else:
                    candidate = await conn.fetchval(
                        select_any, caller.identity,
                    )
                if candidate is not None:
                    claimed = await conn.fetchrow(claim_sql, candidate)
                    # claimed can be None if another waiter beat us to the
                    # UPDATE — fall through and keep polling.
                    if claimed is not None:
                        return {
                            "event": dict(claimed),
                            "timed_out": False,
                            "waited_sec": waited,
                        }

            if waited >= effective_timeout:
                break
            await asyncio.sleep(_POLL_INTERVAL_SEC)
            waited += _POLL_INTERVAL_SEC

        return {
            "event": None,
            "timed_out": True,
            "waited_sec": waited,
        }

    # ──────────────────── ack_event ────────────────────

    @mcp.tool()
    async def ack_event(event_id: str) -> dict[str, Any]:
        """Mark `event_id` as consumed. Only the recipient may ack.

        Valid transitions are `pending → consumed` and `delivered →
        consumed`. If the row doesn't exist, isn't owned by the caller, or
        is already consumed, a ValueError is raised that distinguishes
        each case so callers can surface a useful message.
        """
        caller = require_caller()
        async with state.pool.acquire() as conn:
            row = await conn.fetchrow(
                """
                UPDATE agent_events
                   SET status = 'consumed',
                       consumed_at = datetime_now()
                 WHERE event_id = $1
                   AND to_identity = $2
                   AND status IN ('pending','delivered')
                RETURNING event_id, from_identity, to_identity, event_type,
                          payload, status, created_at, delivered_at,
                          consumed_at;
                """,
                event_id, caller.identity,
            )
            if row is None:
                # Disambiguate the failure for a better error message.
                existing = await conn.fetchrow(
                    "SELECT to_identity, status FROM agent_events "
                    "WHERE event_id = $1",
                    event_id,
                )
                if existing is None:
                    raise ValueError(f"no event with id {event_id!r}")
                if existing["to_identity"] != caller.identity:
                    raise PermissionError(
                        f"event {event_id!r} is not addressed to "
                        f"{caller.identity!r}",
                    )
                if existing["status"] == "consumed":
                    raise ValueError(
                        f"event {event_id!r} already consumed",
                    )
                # Shouldn't happen given the CHECK, but be defensive.
                raise ValueError(
                    f"event {event_id!r} in unexpected state "
                    f"{existing['status']!r}",
                )
        return dict(row)

    # ──────────────────── query_events ────────────────────

    @mcp.tool()
    async def query_events(
        role: str = "recipient",
        status: str | None = None,
        limit: int = 50,
    ) -> dict[str, Any]:
        """List events visible to the caller.

        `role` selects which side of the event to filter on:
          - 'recipient' → events where to_identity   = caller.identity
          - 'sender'    → events where from_identity = caller.identity
          - 'both'      → either side

        Optional `status` narrows to 'pending' / 'delivered' / 'consumed'.
        """
        caller = require_caller()
        if role not in ("recipient", "sender", "both"):
            raise ValueError(
                f"role must be 'recipient', 'sender', or 'both'; got {role!r}",
            )
        if status is not None and status not in (
            "pending", "delivered", "consumed",
        ):
            raise ValueError(
                f"status must be 'pending', 'delivered', 'consumed', or null; "
                f"got {status!r}",
            )

        if role == "recipient":
            side_clause = "to_identity = $1"
        elif role == "sender":
            side_clause = "from_identity = $1"
        else:  # both
            side_clause = "(to_identity = $1 OR from_identity = $1)"

        args: list[Any] = [caller.identity]
        if status is not None:
            args.append(status)
            status_clause = f"AND status = ${len(args)}"
        else:
            status_clause = ""

        args.append(limit)
        limit_placeholder = f"${len(args)}"

        sql = f"""
            SELECT event_id, from_identity, to_identity, event_type,
                   payload, status, created_at, delivered_at, consumed_at
              FROM agent_events
             WHERE {side_clause} {status_clause}
             ORDER BY created_at DESC
             LIMIT {limit_placeholder}
        """
        async with state.pool.acquire() as conn:
            rows = await conn.fetch(sql, *args)
        return {"events": [dict(r) for r in rows], "count": len(rows)}
