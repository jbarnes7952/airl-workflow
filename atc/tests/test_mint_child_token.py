"""Tests for the Phase 10 `mint_child_token` tool.

These tests require a live Postgres with the ATC schema loaded — set the
`ATC_TEST_DB=1` environment variable along with the PG* connection vars to
actually run them. Otherwise they skip cleanly so local/CI runs without a DB
don't fail.

We exercise `_mint_child_token_impl` directly (bypassing FastMCP's tool
decorator) with a synthetic TokenRecord — that's how we can simulate callers
of different roles without spinning up a real auth path.
"""

from __future__ import annotations

import os

import asyncpg
import pytest

from atc.auth import TokenRecord
from atc.tools.tokens import _mint_child_token_impl

# pytest-asyncio auto-mode is enabled via pyproject.toml.


# ─────────────────────────── fixtures ───────────────────────────


@pytest.fixture
async def pool():
    """Yield an asyncpg pool, or skip if no test DB is configured."""
    if os.environ.get("ATC_TEST_DB") != "1":
        pytest.skip("set ATC_TEST_DB=1 to run DB-backed tests")
    pool = await asyncpg.create_pool(
        host=os.environ.get("PGHOST", "127.0.0.1"),
        port=int(os.environ.get("PGPORT", "5433")),
        user=os.environ.get("PGUSER", "atc"),
        password=os.environ.get("PGPASSWORD"),
        database=os.environ.get("PGDATABASE", "atc"),
        min_size=1,
        max_size=2,
    )
    try:
        yield pool
    finally:
        await pool.close()


def _director() -> TokenRecord:
    return TokenRecord(
        identity="director:workflow:tbarnes:01",
        role="director",
        parent_identity=None,
    )


def _supervisor() -> TokenRecord:
    return TokenRecord(
        identity="supervisor:atc:tbarnes:01",
        role="supervisor",
        parent_identity="director:workflow:tbarnes:01",
    )


# ─────────────────────────── happy paths ───────────────────────────


async def test_director_mints_supervisor_succeeds(pool):
    caller = _director()
    target = "supervisor:atc:tbarnes:42"
    try:
        out = await _mint_child_token_impl(
            pool,
            caller,
            parent_identity=caller.identity,
            target_identity=target,
            target_role="supervisor",
            ttl_seconds=300,
        )
    finally:
        # Best-effort cleanup so repeated runs don't accumulate rows.
        async with pool.acquire() as conn:
            await conn.execute(
                "DELETE FROM ephemeral_tokens WHERE identity=$1;", target,
            )
            await conn.execute(
                "DELETE FROM audit_log WHERE target=$1 "
                "AND action='mint_child_token';",
                target,
            )

    assert out["identity"] == target
    assert out["role"] == "supervisor"
    assert isinstance(out["token"], str) and len(out["token"]) == 64
    assert out["expires_at"]  # non-empty timestamp string


async def test_supervisor_mints_worker_succeeds(pool):
    caller = _supervisor()
    target = "worker:atc:tbarnes:77"
    try:
        out = await _mint_child_token_impl(
            pool,
            caller,
            parent_identity=caller.identity,
            target_identity=target,
            target_role="worker",
            ttl_seconds=600,
        )
    finally:
        async with pool.acquire() as conn:
            await conn.execute(
                "DELETE FROM ephemeral_tokens WHERE identity=$1;", target,
            )
            await conn.execute(
                "DELETE FROM audit_log WHERE target=$1 "
                "AND action='mint_child_token';",
                target,
            )

    assert out["identity"] == target
    assert out["role"] == "worker"
    assert len(out["token"]) == 64


# ─────────────────────────── sad paths ───────────────────────────


async def test_director_mints_worker_rejected(pool):
    caller = _director()
    with pytest.raises(PermissionError):
        await _mint_child_token_impl(
            pool,
            caller,
            parent_identity=caller.identity,
            target_identity="worker:atc:tbarnes:01",
            target_role="worker",
            ttl_seconds=300,
        )


async def test_ttl_clamp_rejects_out_of_range(pool):
    caller = _director()
    with pytest.raises(ValueError):
        await _mint_child_token_impl(
            pool,
            caller,
            parent_identity=caller.identity,
            target_identity="supervisor:atc:tbarnes:99",
            target_role="supervisor",
            ttl_seconds=30,  # below MIN
        )
    with pytest.raises(ValueError):
        await _mint_child_token_impl(
            pool,
            caller,
            parent_identity=caller.identity,
            target_identity="supervisor:atc:tbarnes:99",
            target_role="supervisor",
            ttl_seconds=100000,  # above MAX
        )


