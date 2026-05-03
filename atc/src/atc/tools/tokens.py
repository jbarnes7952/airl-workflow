"""Phase 10 — ephemeral child-token minting.

Tools:
  mint_child_token(parent_identity, target_identity, target_role, ttl_seconds=14400)

A Director may mint for {supervisor, researcher}; a Supervisor may mint for
{worker, critic, test-enforcer}. All other roles are rejected. Tokens are
cryptographically random 256-bit values (64 hex chars) inserted into the
`ephemeral_tokens` table with an expiry computed in Postgres (UTC).

Both the INSERT into ephemeral_tokens and the INSERT into audit_log run in
the same transaction; either both land or neither does.

Authorization is enforced from the bearer-token identity. The caller-supplied
`parent_identity` argument is sanity-checked against `caller.identity` — the
row's parent_identity always comes from `caller.identity`, never from the
wire argument.
"""

from __future__ import annotations

import json
import logging
import secrets
from typing import Any

import asyncpg
from mcp.server.fastmcp import FastMCP

from atc.auth import TokenRecord
from atc.context import require_caller

log = logging.getLogger("atc.tools.tokens")


# Who may mint for whom.
_ALLOWED_MINT: dict[str, frozenset[str]] = {
    "operator": frozenset({"director", "supervisor", "worker", "critic", "researcher", "test-enforcer"}),
    "director": frozenset({"supervisor", "researcher"}),
    "supervisor": frozenset({"worker", "critic", "test-enforcer"}),
}

_MIN_TTL_SEC = 60
_MAX_TTL_SEC = 86400  # 24h


async def _mint_child_token_impl(
    pool: asyncpg.Pool,
    caller: TokenRecord,
    parent_identity: str,
    target_identity: str,
    target_role: str,
    ttl_seconds: int,
) -> dict[str, Any]:
    """Core minting logic — kept separate from the @mcp.tool() wrapper so
    tests can exercise it directly with a synthetic TokenRecord.
    """
    # Parent identity must match the authenticated caller — never trust the
    # client-supplied value, but fail loudly if it disagrees so that caller
    # bugs surface early rather than silently being papered over.
    if parent_identity != caller.identity:
        raise PermissionError("parent_identity must equal caller identity")

    allowed = _ALLOWED_MINT.get(caller.role)
    if allowed is None:
        raise PermissionError(
            f"role {caller.role!r} may not mint child tokens",
        )
    if target_role not in allowed:
        raise PermissionError(
            f"role {caller.role!r} may not mint tokens for target_role "
            f"{target_role!r}; allowed: {sorted(allowed)}",
        )

    expected_prefix = f"{target_role}:"
    if not target_identity.startswith(expected_prefix):
        raise ValueError(
            f"target_identity {target_identity!r} must start with "
            f"{expected_prefix!r}",
        )

    if ttl_seconds < _MIN_TTL_SEC:
        raise ValueError(
            f"ttl_seconds={ttl_seconds} below minimum {_MIN_TTL_SEC}",
        )
    if ttl_seconds > _MAX_TTL_SEC:
        raise ValueError(
            f"ttl_seconds={ttl_seconds} above maximum {_MAX_TTL_SEC}",
        )

    token = secrets.token_hex(32)  # 64 hex chars = 256 bits of entropy
    detail = json.dumps({"role": target_role, "ttl_seconds": ttl_seconds})

    async with pool.acquire() as conn:
        async with conn.transaction():
            row = await conn.fetchrow(
                """
                INSERT INTO ephemeral_tokens
                    (token, identity, role, parent_identity, expires_at, created_at)
                VALUES ($1, $2, $3, $4,
                        to_char((now() AT TIME ZONE 'UTC')
                                + make_interval(secs => $5),
                                'YYYY-MM-DD HH24:MI:SS'),
                        datetime_now())
                RETURNING token, identity, role, expires_at;
                """,
                token, target_identity, target_role, caller.identity, ttl_seconds,
            )
            await conn.execute(
                """
                INSERT INTO audit_log (actor, action, target, detail, logged_at)
                VALUES ($1, 'mint_child_token', $2, $3, datetime_now());
                """,
                caller.identity, target_identity, detail,
            )

    log.info(
        "minted ephemeral token for %s (role=%s, ttl=%ss) parent=%s",
        target_identity, target_role, ttl_seconds, caller.identity,
    )
    return dict(row)


def register_tools(mcp: FastMCP, state: Any) -> None:
    """Attach Phase 10 tools to the FastMCP instance. `state` carries the pool."""

    @mcp.tool()
    async def mint_child_token(
        parent_identity: str,
        target_identity: str,
        target_role: str,
        ttl_seconds: int = 14400,
    ) -> dict[str, Any]:
        """Mint a short-lived bearer token for a child agent.

        Director may mint for: supervisor, researcher.
        Supervisor may mint for: worker, critic, test-enforcer.
        Others may not mint.

        The `parent_identity` arg is sanity-checked against caller.identity —
        the stored parent_identity comes from caller.identity, never from the
        arg.
        """
        caller = require_caller()
        return await _mint_child_token_impl(
            state.pool,
            caller,
            parent_identity=parent_identity,
            target_identity=target_identity,
            target_role=target_role,
            ttl_seconds=ttl_seconds,
        )
