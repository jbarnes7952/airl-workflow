"""Tests for _request_deploy_impl.

Covers happy-path insert, dedup on identical pending targets, fresh
inserts for non-matching targets, no-dedup across non-pending rows,
and audit_log emission on every call.

DB-gated — skips unless ATC_TEST_DB=1.
"""

from __future__ import annotations

import os
import uuid

import pytest

if os.environ.get("ATC_TEST_DB") != "1":
    pytest.skip(
        "ATC_TEST_DB=1 not set; skipping DB-backed request_deploy tests",
        allow_module_level=True,
    )

import asyncpg  # noqa: E402

from atc.tools.deploy import _request_deploy_impl  # noqa: E402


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
        max_size=4,
        command_timeout=10,
    )
    try:
        yield p
    finally:
        await p.close()


@pytest.fixture
async def director(pool):
    identity = _u("director:atc:tuser")
    async with pool.acquire() as conn:
        await conn.execute(
            "INSERT INTO agents (identity, user_id, role, status, "
            "  heartbeat_at, created_at, updated_at) "
            "VALUES ($1, 'default', 'director', 'active', "
            "  datetime_now(), datetime_now(), datetime_now())",
            identity,
        )
    yield identity
    async with pool.acquire() as conn:
        await conn.execute("DELETE FROM audit_log WHERE actor = $1", identity)
        await conn.execute(
            "DELETE FROM deploy_requests WHERE requested_by = $1", identity,
        )
        await conn.execute("DELETE FROM agents WHERE identity = $1", identity)


async def test_request_deploy_inserts_new_row(pool, director):
    targets = [_u("svc-a"), _u("svc-b")]
    reason = _u("r")
    out = await _request_deploy_impl(
        pool, director, targets=targets, reason=reason,
    )
    assert out["dedup"] is False
    assert out["status"] == "pending"
    assert out["reason"] == reason
    assert out["targets"] == sorted(targets)

    async with pool.acquire() as conn:
        row = await conn.fetchrow(
            "SELECT status, requested_by, targets, reason "
            "  FROM deploy_requests WHERE id = $1",
            out["id"],
        )
    assert row["status"] == "pending"
    assert row["requested_by"] == director
    assert list(row["targets"]) == sorted(targets)
    assert row["reason"] == reason


async def test_request_deploy_dedups_on_identical_pending(pool, director):
    """Second call with the same targets returns the same id + dedup=True
    and does NOT insert a second row."""
    targets = [_u("svc")]
    first = await _request_deploy_impl(pool, director, targets=targets)
    assert first["dedup"] is False

    second = await _request_deploy_impl(pool, director, targets=targets)
    assert second["dedup"] is True
    assert second["id"] == first["id"]

    async with pool.acquire() as conn:
        count = await conn.fetchval(
            "SELECT COUNT(*) FROM deploy_requests WHERE requested_by = $1",
            director,
        )
    assert count == 1


async def test_request_deploy_dedup_order_insensitive(pool, director):
    """Same target set in a different order still dedups — deduping
    normalizes on a sorted array."""
    a, b = _u("a"), _u("b")
    first = await _request_deploy_impl(pool, director, targets=[a, b])
    second = await _request_deploy_impl(pool, director, targets=[b, a])
    assert second["dedup"] is True
    assert second["id"] == first["id"]


async def test_request_deploy_different_targets_create_new_row(pool, director):
    first = await _request_deploy_impl(
        pool, director, targets=[_u("t1")],
    )
    second = await _request_deploy_impl(
        pool, director, targets=[_u("t2")],
    )
    assert second["dedup"] is False
    assert second["id"] != first["id"]


async def test_request_deploy_non_pending_does_not_dedup(pool, director):
    """A completed/failed row with identical targets must NOT shadow a
    new request — dedup only applies to pending rows."""
    targets = [_u("svc")]
    first = await _request_deploy_impl(pool, director, targets=targets)
    async with pool.acquire() as conn:
        await conn.execute(
            "UPDATE deploy_requests SET status='completed', "
            "  completed_at=datetime_now(), exit_code=0 "
            "WHERE id = $1",
            first["id"],
        )
    second = await _request_deploy_impl(pool, director, targets=targets)
    assert second["dedup"] is False
    assert second["id"] != first["id"]


async def test_request_deploy_writes_audit_log(pool, director):
    targets = [_u("svc")]
    out = await _request_deploy_impl(pool, director, targets=targets)
    # Second call dedups; the impl distinguishes the two cases via the
    # action column ('request_deploy' vs 'request_deploy_dedup').
    out2 = await _request_deploy_impl(pool, director, targets=targets)
    assert out2["dedup"] is True

    async with pool.acquire() as conn:
        rows = await conn.fetch(
            "SELECT action, target FROM audit_log "
            " WHERE actor = $1 AND action LIKE 'request_deploy%' "
            " ORDER BY id",
            director,
        )
    actions = [r["action"] for r in rows]
    assert "request_deploy" in actions
    assert "request_deploy_dedup" in actions
    # Both audit rows point at the same (original) id.
    ids = {r["target"] for r in rows}
    assert ids == {str(out["id"])}


async def test_request_deploy_rejects_empty_targets(pool, director):
    with pytest.raises(ValueError, match="targets must be non-empty"):
        await _request_deploy_impl(pool, director, targets=[])
