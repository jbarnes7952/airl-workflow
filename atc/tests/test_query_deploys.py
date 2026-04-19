"""Tests for _query_deploys_impl.

Covers status='all', status filter, limit, and id-DESC ordering.

DB-gated — skips unless ATC_TEST_DB=1.
"""

from __future__ import annotations

import os
import uuid

import pytest

if os.environ.get("ATC_TEST_DB") != "1":
    pytest.skip(
        "ATC_TEST_DB=1 not set; skipping DB-backed query_deploys tests",
        allow_module_level=True,
    )

import asyncpg  # noqa: E402

from atc.tools.deploy import _query_deploys_impl  # noqa: E402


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


@pytest.fixture
async def seeded(pool):
    """Seed 5 deploy_requests rows with a unique requester so other
    concurrent test runs don't pollute assertions. Tear down on exit."""
    requester = _u("director:atc:qtuser")
    created_ids: list[int] = []
    async with pool.acquire() as conn:
        await conn.execute(
            "INSERT INTO agents (identity, user_id, role, status, "
            "  heartbeat_at, created_at, updated_at) "
            "VALUES ($1, 'default', 'director', 'active', "
            "  datetime_now(), datetime_now(), datetime_now())",
            requester,
        )
        for status in ("pending", "pending", "running", "completed", "failed"):
            row_id = await conn.fetchval(
                "INSERT INTO deploy_requests (targets, reason, requested_by, status) "
                "VALUES ($1, $2, $3, $4) RETURNING id",
                [_u("svc")], "qtest", requester, status,
            )
            created_ids.append(row_id)
    yield requester, created_ids
    async with pool.acquire() as conn:
        await conn.execute(
            "DELETE FROM deploy_requests WHERE id = ANY($1::bigint[])",
            created_ids,
        )
        await conn.execute("DELETE FROM agents WHERE identity = $1", requester)


async def test_query_all_returns_every_row(pool, seeded):
    requester, ids = seeded
    out = await _query_deploys_impl(pool, status="all", limit=100)
    returned = {r["id"] for r in out["rows"]} & set(ids)
    assert returned == set(ids)


async def test_query_status_filter(pool, seeded):
    requester, ids = seeded
    out = await _query_deploys_impl(pool, status="pending", limit=100)
    statuses = {r["status"] for r in out["rows"] if r["id"] in ids}
    # Only the two pending rows from our seed set should appear.
    assert statuses == {"pending"}
    our_pending = [r for r in out["rows"] if r["id"] in ids]
    assert len(our_pending) == 2

    out_running = await _query_deploys_impl(pool, status="running", limit=100)
    our_running = [r for r in out_running["rows"] if r["id"] in ids]
    assert len(our_running) == 1
    assert our_running[0]["status"] == "running"


async def test_query_respects_limit(pool, seeded):
    _, ids = seeded
    out = await _query_deploys_impl(pool, status="all", limit=2)
    assert out["count"] == 2
    assert len(out["rows"]) == 2


async def test_query_orders_newest_first(pool, seeded):
    """Rows come back in id DESC."""
    _, ids = seeded
    out = await _query_deploys_impl(pool, status="all", limit=100)
    # Extract only our seeded ids in the order returned and assert
    # they're strictly decreasing.
    ours_in_order = [r["id"] for r in out["rows"] if r["id"] in ids]
    assert ours_in_order == sorted(ours_in_order, reverse=True)
    # Also confirm newest of the seeded set is returned first among ours.
    assert ours_in_order[0] == max(ids)


async def test_query_rejects_bad_limit(pool):
    with pytest.raises(ValueError, match="limit must be"):
        await _query_deploys_impl(pool, limit=0)
    with pytest.raises(ValueError, match="limit must be"):
        await _query_deploys_impl(pool, limit=10_001)
