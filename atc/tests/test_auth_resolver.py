"""Tests for verify_token_async — the ephemeral-token resolver.

These tests are DB-backed. They talk to a real Postgres (the one at
PGHOST/PGPORT) and require that migration 009 (ephemeral_tokens) has
been applied. To keep CI from running them on laptops without a DB
handy, the entire module is skipped unless ATC_TEST_DB=1 is set in
the environment.

Each test cleans up the rows it inserts — we do not rely on txn
rollback because asyncpg pool-acquired connections commit autonomously
and `fire-and-forget` last_used_at writes may run after the test body
completes.
"""

from __future__ import annotations

import os
import uuid

import pytest

# Skip the entire module cleanly if the DB fixture isn't opted into.
if os.environ.get("ATC_TEST_DB") != "1":
    pytest.skip(
        "ATC_TEST_DB=1 not set; skipping DB-backed auth resolver tests",
        allow_module_level=True,
    )

import asyncpg  # noqa: E402

from atc.auth import (  # noqa: E402
    InvalidTokenError,
    TokenRecord,
    verify_token_async,
)


# ────────────────────────── fixtures ──────────────────────────


@pytest.fixture
async def pool():
    """An asyncpg pool wired to the same env as production."""
    p = await asyncpg.create_pool(
        host=os.environ.get("PGHOST", "127.0.0.1"),
        port=int(os.environ.get("PGPORT", "5433")),
        user=os.environ.get("PGUSER", "atc"),
        password=os.environ.get("PGPASSWORD"),
        database=os.environ.get("PGDATABASE", "atc"),
        min_size=1,
        max_size=4,
        command_timeout=10,
    )
    try:
        yield p
    finally:
        await p.close()


@pytest.fixture
async def cleanup_tokens(pool):
    """Yield a list for tests to append tokens they insert; delete on teardown."""
    inserted: list[str] = []
    yield inserted
    if inserted:
        async with pool.acquire() as conn:
            await conn.execute(
                "DELETE FROM ephemeral_tokens WHERE token = ANY($1::text[])",
                inserted,
            )


async def _insert_ephemeral(
    pool,
    *,
    token: str,
    identity: str,
    role: str,
    parent_identity: str | None,
    expires_at: str,
    revoked: bool = False,
) -> None:
    """Insert a minimal ephemeral_tokens row.

    `expires_at` is a 'YYYY-MM-DD HH:MM:SS' UTC string to match the
    schema's TEXT storage convention.
    """
    async with pool.acquire() as conn:
        await conn.execute(
            """
            INSERT INTO ephemeral_tokens
                (token, identity, role, parent_identity, expires_at, revoked_at)
            VALUES ($1, $2, $3, $4, $5, $6)
            """,
            token,
            identity,
            role,
            parent_identity,
            expires_at,
            (
                "2000-01-01 00:00:00" if revoked else None
            ),
        )


def _uniq(prefix: str) -> str:
    return f"{prefix}-{uuid.uuid4().hex[:12]}"


# ────────────────────────── tests ──────────────────────────


async def test_static_wins_over_ephemeral(pool, cleanup_tokens):
    """When a token exists in BOTH the static map and ephemeral_tokens,
    the static record must win — that's the security-critical invariant
    (static tokens have been vetted and committed; ephemeral tokens are
    runtime-minted and should never shadow a committed director token)."""
    token = _uniq("collide")
    await _insert_ephemeral(
        pool,
        token=token,
        identity="bogus",
        role="worker",
        parent_identity=None,
        expires_at="2099-01-01 00:00:00",
    )
    cleanup_tokens.append(token)

    static = {token: TokenRecord(identity="real", role="director", parent_identity=None)}
    got = await verify_token_async(token, static, pool)

    assert got.identity == "real"
    assert got.role == "director"
    assert got.parent_identity is None


async def test_ephemeral_hit_returns_record(pool, cleanup_tokens):
    """A valid ephemeral row (not revoked, not expired) must be returned
    as a TokenRecord with identity/role/parent_identity matching the row."""
    token = _uniq("good")
    await _insert_ephemeral(
        pool,
        token=token,
        identity="worker:atc:01",
        role="worker",
        parent_identity="supervisor:atc:01",
        expires_at="2099-01-01 00:00:00",
    )
    cleanup_tokens.append(token)

    got = await verify_token_async(token, {}, pool)

    assert got.identity == "worker:atc:01"
    assert got.role == "worker"
    assert got.parent_identity == "supervisor:atc:01"


async def test_revoked_and_expired_reject(pool, cleanup_tokens):
    """Revoked rows must raise InvalidTokenError('token revoked');
    expired rows must raise InvalidTokenError('token expired').
    The error message text is part of the caller contract — the
    middleware surfaces it verbatim in the 401 body."""
    revoked_token = _uniq("revoked")
    expired_token = _uniq("expired")

    await _insert_ephemeral(
        pool,
        token=revoked_token,
        identity="worker:atc:02",
        role="worker",
        parent_identity=None,
        expires_at="2099-01-01 00:00:00",
        revoked=True,
    )
    cleanup_tokens.append(revoked_token)

    await _insert_ephemeral(
        pool,
        token=expired_token,
        identity="worker:atc:03",
        role="worker",
        parent_identity=None,
        # Well in the past — PG text-compare against now() UTC will reject.
        expires_at="2000-01-01 00:00:00",
    )
    cleanup_tokens.append(expired_token)

    with pytest.raises(InvalidTokenError) as revoked_exc:
        await verify_token_async(revoked_token, {}, pool)
    assert "revoked" in str(revoked_exc.value)

    with pytest.raises(InvalidTokenError) as expired_exc:
        await verify_token_async(expired_token, {}, pool)
    assert "expired" in str(expired_exc.value)
