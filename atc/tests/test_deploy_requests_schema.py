"""Schema tests for 012_deploy_requests.sql.

Applies the migration idempotently and asserts the table shape, defaults,
CHECK constraint, partial index, and the agents role extension all match
the spec.

DB-gated — skips unless ATC_TEST_DB=1.
"""

from __future__ import annotations

import os
import uuid
from pathlib import Path

import pytest

if os.environ.get("ATC_TEST_DB") != "1":
    pytest.skip(
        "ATC_TEST_DB=1 not set; skipping DB-backed deploy_requests schema tests",
        allow_module_level=True,
    )

import asyncpg  # noqa: E402


_MIGRATION_PATH = (
    Path(__file__).resolve().parents[1] / "schema" / "012_deploy_requests.sql"
)


def _u(prefix: str) -> str:
    return f"{prefix}-{uuid.uuid4().hex[:10]}"


@pytest.fixture
async def pool():
    p = await asyncpg.create_pool(
        host=os.environ.get("PGHOST", "127.0.0.1"),
        port=int(os.environ.get("PGPORT", "5433")),
        user=os.environ.get("PGUSER", "atc"),
        password=os.environ.get("PGPASSWORD"),
        database=os.environ.get("PGDATABASE", "atc_test"),
        min_size=1,
        max_size=2,
        command_timeout=10,
    )
    try:
        yield p
    finally:
        await p.close()


async def test_migration_applies_idempotently(pool):
    """Running 012 twice must be a no-op — CREATE TABLE IF NOT EXISTS,
    DROP CONSTRAINT IF EXISTS + ALTER ADD CONSTRAINT, and idempotent
    INSERT INTO schema_migrations."""
    sql = _MIGRATION_PATH.read_text()
    async with pool.acquire() as conn:
        await conn.execute(sql)
        await conn.execute(sql)  # second run must succeed too


async def test_deploy_requests_columns(pool):
    """Every column the tools touch is present with the expected type,
    nullability, and default. Timestamps are TEXT + datetime_now(),
    matching the repo convention (see 001_initial.sql)."""
    async with pool.acquire() as conn:
        rows = await conn.fetch(
            """
            SELECT column_name, data_type, udt_name, is_nullable, column_default
              FROM information_schema.columns
             WHERE table_name = 'deploy_requests'
             ORDER BY ordinal_position
            """,
        )
    cols = {r["column_name"]: r for r in rows}

    expected = {
        "id":           ("bigint",  "NO"),
        "targets":      ("ARRAY",   "NO"),
        "reason":       ("text",    "NO"),
        "status":       ("text",    "NO"),
        "requested_by": ("text",    "NO"),
        "claimed_by":   ("text",    "YES"),
        "claimed_at":   ("text",    "YES"),
        "completed_at": ("text",    "YES"),
        "exit_code":    ("integer", "YES"),
        "log_excerpt":  ("text",    "YES"),
        "created_at":   ("text",    "NO"),
    }

    assert set(cols) == set(expected), (
        f"column set mismatch; extras={set(cols)-set(expected)}, "
        f"missing={set(expected)-set(cols)}"
    )
    for name, (dtype, nullable) in expected.items():
        assert cols[name]["data_type"] == dtype, (
            f"{name}: expected type {dtype}, got {cols[name]['data_type']}"
        )
        assert cols[name]["is_nullable"] == nullable, (
            f"{name}: nullable mismatch ({cols[name]['is_nullable']})"
        )

    # targets is TEXT[] (pg_catalog udt name).
    assert cols["targets"]["udt_name"] == "_text"

    # Defaults on reason/status/created_at.
    assert "'manual'" in (cols["reason"]["column_default"] or "")
    assert "'pending'" in (cols["status"]["column_default"] or "")
    assert "datetime_now" in (cols["created_at"]["column_default"] or "")


async def test_status_check_rejects_unknown(pool):
    """Status CHECK accepts the four declared values and rejects anything
    else (sad path)."""
    async with pool.acquire() as conn:
        # Positive: each valid status round-trips cleanly.
        for status in ("pending", "running", "completed", "failed"):
            row_id = await conn.fetchval(
                "INSERT INTO deploy_requests (targets, requested_by, status) "
                "VALUES ($1, $2, $3) RETURNING id",
                ["atc"], "director:test:tbarnes:01", status,
            )
            await conn.execute(
                "DELETE FROM deploy_requests WHERE id = $1", row_id,
            )

        # Negative: 'garbage' must fail the CHECK.
        with pytest.raises(asyncpg.CheckViolationError):
            await conn.execute(
                "INSERT INTO deploy_requests (targets, requested_by, status) "
                "VALUES ($1, $2, $3)",
                ["atc"], "director:test:tbarnes:01", "garbage",
            )


async def test_partial_index_present(pool):
    """The partial index on (status, id) WHERE status IN ('pending','running')
    exists and its predicate names both hot-path statuses."""
    async with pool.acquire() as conn:
        indexdef = await conn.fetchval(
            "SELECT indexdef FROM pg_indexes "
            "WHERE indexname = 'idx_deploy_requests_status_id' "
            "  AND tablename = 'deploy_requests'",
        )
    assert indexdef is not None, "idx_deploy_requests_status_id missing"
    # Predicate wording varies by pg version; assert on meaningful tokens.
    assert "status" in indexdef
    assert "'pending'" in indexdef
    assert "'running'" in indexdef


async def test_agents_role_accepts_deployer(pool):
    """agents_role_check must accept role='deployer' after migration 012."""
    identity = _u("deployer:nas:tuser")
    async with pool.acquire() as conn:
        try:
            await conn.execute(
                "INSERT INTO agents (identity, user_id, role, status, "
                "  heartbeat_at, created_at, updated_at) "
                "VALUES ($1, 'default', 'deployer', 'active', "
                "  datetime_now(), datetime_now(), datetime_now())",
                identity,
            )
            role = await conn.fetchval(
                "SELECT role FROM agents WHERE identity = $1", identity,
            )
            assert role == "deployer"
        finally:
            await conn.execute(
                "DELETE FROM agents WHERE identity = $1", identity,
            )


async def test_agents_role_rejects_unknown(pool):
    """Control: agents_role_check still rejects genuinely bogus roles."""
    identity = _u("agent:bogus:tuser")
    async with pool.acquire() as conn:
        with pytest.raises(asyncpg.CheckViolationError):
            await conn.execute(
                "INSERT INTO agents (identity, user_id, role, status, "
                "  heartbeat_at, created_at, updated_at) "
                "VALUES ($1, 'default', 'unknown-role', 'active', "
                "  datetime_now(), datetime_now(), datetime_now())",
                identity,
            )
