"""Bearer-token loading and verification for ATC.

Tokens file shape (JSON):

    {
      "<opaque-token-string>": {
        "identity": "director:workflow:tbarnes:01",
        "role": "director",
        "parent": null
      },
      ...
    }

The opaque token string is what clients present in the Authorization header.
`identity`, `role`, and `parent` are what ATC uses to authorize tool calls.
"""

import json
from dataclasses import dataclass
from pathlib import Path


@dataclass(frozen=True)
class TokenRecord:
    identity: str
    role: str
    parent_identity: str | None


class InvalidTokenError(Exception):
    """Raised when a presented bearer token doesn't match any record."""


def load_tokens(path: str | Path) -> dict[str, TokenRecord]:
    """Read the tokens file into a token → TokenRecord mapping.

    Missing file is treated as an empty mapping — ATC can start without
    any tokens provisioned yet. In that state, every authenticated call
    will be rejected (no one can match), but the container stays up so
    tokens can be added and the daemon restarted.
    """
    p = Path(path)
    if not p.exists():
        return {}
    raw = json.loads(p.read_text())
    out: dict[str, TokenRecord] = {}
    for token, record in raw.items():
        out[token] = TokenRecord(
            identity=record["identity"],
            role=record["role"],
            parent_identity=record.get("parent"),
        )
    return out


def verify_token(
    token: str,
    tokens: dict[str, TokenRecord],
) -> TokenRecord:
    """Look up a bearer token; raise InvalidTokenError if unknown."""
    record = tokens.get(token)
    if record is None:
        raise InvalidTokenError("unknown bearer token")
    return record


async def verify_token_async(
    token: str,
    tokens: dict[str, TokenRecord],
    pool,  # asyncpg.Pool | None
) -> TokenRecord:
    """Resolve a bearer token. Static map wins; ephemeral_tokens is the fallback.

    On ephemeral hit, validates revoked_at IS NULL AND expires_at > now(),
    fires a best-effort `last_used_at` update (fire-and-forget), and returns
    a TokenRecord. On expired/revoked: InvalidTokenError.

    When pool is None, falls back to static-only (boot-time safety).
    """
    record = tokens.get(token)
    if record is not None:
        return record
    if pool is None:
        raise InvalidTokenError("unknown bearer token")

    async with pool.acquire() as conn:
        row = await conn.fetchrow(
            """
            SELECT identity, role, parent_identity, revoked_at, expires_at
              FROM ephemeral_tokens
             WHERE token = $1
            """,
            token,
        )
    if row is None:
        raise InvalidTokenError("unknown bearer token")
    if row["revoked_at"] is not None:
        raise InvalidTokenError("token revoked")
    # expires_at is stored as TEXT in 'YYYY-MM-DD HH:MM:SS' UTC. Compare
    # server-side via a second round trip to avoid Python timezone drift.
    still_valid = await _expires_in_future(pool, token)
    if not still_valid:
        raise InvalidTokenError("token expired")

    # Fire-and-forget last_used_at update. Do NOT block the request path.
    import asyncio as _asyncio  # local import to avoid module-level dep change
    _asyncio.create_task(_touch_last_used(pool, token))

    return TokenRecord(
        identity=row["identity"],
        role=row["role"],
        parent_identity=row["parent_identity"],
    )


async def _expires_in_future(pool, token: str) -> bool:
    async with pool.acquire() as conn:
        r = await conn.fetchval(
            "SELECT expires_at > to_char(now() AT TIME ZONE 'UTC', "
            "'YYYY-MM-DD HH24:MI:SS') "
            "FROM ephemeral_tokens WHERE token = $1",
            token,
        )
    return bool(r)


async def _touch_last_used(pool, token: str) -> None:
    try:
        async with pool.acquire() as conn:
            await conn.execute(
                "UPDATE ephemeral_tokens SET last_used_at = datetime_now() "
                "WHERE token = $1",
                token,
            )
    except Exception:
        # Best-effort telemetry; swallow to avoid unhandled-task-exception logs.
        pass


def extract_bearer(authorization_header: str | None) -> str:
    """Parse an Authorization header, returning the bearer token portion."""
    if not authorization_header:
        raise InvalidTokenError("missing Authorization header")
    parts = authorization_header.split(None, 1)
    if len(parts) != 2 or parts[0].lower() != "bearer":
        raise InvalidTokenError("Authorization header must be 'Bearer <token>'")
    return parts[1].strip()
