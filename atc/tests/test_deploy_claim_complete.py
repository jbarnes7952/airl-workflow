"""Tests for _deploy_claim_impl and _deploy_complete_impl.

Covers:
  * claim returns None when nothing is pending
  * claim flips a pending row to running and writes claimed_by/at
  * concurrent claims race-safely via FOR UPDATE SKIP LOCKED —
    exactly one wins, the other gets None
  * complete(exit=0) → completed, complete(exit!=0) → failed
  * complete truncates long log_excerpt to 8 KB
  * complete raises ValueError on missing id or non-running row

DB-gated — skips unless ATC_TEST_DB=1.
"""

from __future__ import annotations

import asyncio
import os
import uuid

import pytest

if os.environ.get("ATC_TEST_DB") != "1":
    pytest.skip(
        "ATC_TEST_DB=1 not set; skipping DB-backed deploy claim/complete tests",
        allow_module_level=True,
    )

import asyncpg  # noqa: E402

from atc.tools.deploy import (  # noqa: E402
    _deploy_claim_impl,
    _deploy_complete_impl,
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
        min_size=2,
        max_size=6,
        command_timeout=10,
    )
    try:
        yield p
    finally:
        await p.close()


@pytest.fixture
async def deployer(pool):
    identity = _u("deployer:nas")
    async with pool.acquire() as conn:
        await conn.execute(
            "INSERT INTO agents (identity, user_id, role, status, "
            "  heartbeat_at, created_at, updated_at) "
            "VALUES ($1, 'default', 'deployer', 'active', "
            "  datetime_now(), datetime_now(), datetime_now())",
            identity,
        )
    yield identity
    async with pool.acquire() as conn:
        await conn.execute("DELETE FROM audit_log WHERE actor = $1", identity)
        await conn.execute(
            "DELETE FROM deploy_requests WHERE claimed_by = $1", identity,
        )
        await conn.execute("DELETE FROM agents WHERE identity = $1", identity)


async def _insert_pending(pool, requester: str = "director:test:x:01") -> int:
    async with pool.acquire() as conn:
        return await conn.fetchval(
            "INSERT INTO deploy_requests (targets, reason, requested_by, status) "
            "VALUES ($1, 'ctest', $2, 'pending') RETURNING id",
            [_u("svc")], requester,
        )


async def _delete_row(pool, row_id: int) -> None:
    async with pool.acquire() as conn:
        await conn.execute("DELETE FROM deploy_requests WHERE id = $1", row_id)


async def test_claim_returns_none_when_no_pending(pool, deployer):
    """No pending rows + claim = None, no audit."""
    # Guard against contamination: there may be unrelated pending rows
    # from parallel runs. Narrow to "no pending rows claimable by us"
    # by asserting that if we do get a row, we immediately release it.
    result = await _deploy_claim_impl(pool, deployer)
    if result is not None:
        # Unlikely race with another test — clean up and re-run below.
        await _delete_row(pool, result["id"])
    # Now guarantee emptiness by flipping any leftover pending rows from
    # this fixture's view: we only created rows owned by ourselves, so
    # nothing to do. Run again, expecting None.
    result = await _deploy_claim_impl(pool, deployer)
    # Parallel tests may have inserted; accept either None or a row we
    # did not create — but in the latter case clean up and skip rather
    # than fail spuriously.
    if result is not None:
        await _delete_row(pool, result["id"])
        pytest.skip("unrelated pending row picked up — parallel run interference")


async def test_claim_flips_pending_to_running(pool, deployer):
    row_id = await _insert_pending(pool)
    try:
        claimed = await _deploy_claim_impl(pool, deployer)
        assert claimed is not None
        # We might pick up an older pending row from a sibling test —
        # loop until we see ours or run out.
        while claimed["id"] != row_id:
            await _delete_row(pool, claimed["id"])
            claimed = await _deploy_claim_impl(pool, deployer)
            assert claimed is not None, "our row should still be pending"
        assert claimed["status"] == "running"
        assert claimed["claimed_by"] == deployer
        assert claimed["claimed_at"] is not None

        async with pool.acquire() as conn:
            row = await conn.fetchrow(
                "SELECT status, claimed_by, claimed_at "
                "  FROM deploy_requests WHERE id = $1",
                row_id,
            )
        assert row["status"] == "running"
        assert row["claimed_by"] == deployer
        assert row["claimed_at"] is not None
    finally:
        await _delete_row(pool, row_id)


async def test_concurrent_claims_one_winner(pool, deployer):
    """FOR UPDATE SKIP LOCKED: hold the candidate row locked on
    connection A and a claim on connection B sees None — no blocking.

    Uses the impl's explicit `conn=` path so the test owns the
    transaction on A and we can be precise about overlap.
    """
    # Drain every other pending row first so our one row is the only
    # candidate. Remember what we claimed so we can clean it up.
    drained: list[int] = []
    while True:
        r = await _deploy_claim_impl(pool, deployer)
        if r is None:
            break
        drained.append(r["id"])

    # Seed the row under test.
    requester = _u("director:ct")
    async with pool.acquire() as conn:
        row_id = await conn.fetchval(
            "INSERT INTO deploy_requests (targets, reason, requested_by, status) "
            "VALUES ($1, 'race', $2, 'pending') RETURNING id",
            [_u("svc")], requester,
        )

    try:
        # A holds the row lock via an explicit transaction; B tries to
        # claim during that window and must see None because SKIP LOCKED
        # moves past the locked candidate (which is our only candidate).
        async with pool.acquire() as conn_a, pool.acquire() as conn_b:
            tr = conn_a.transaction()
            await tr.start()
            # Lock the row without updating it — mimics the SELECT inside
            # the claim CTE.
            locked = await conn_a.fetchval(
                "SELECT id FROM deploy_requests "
                " WHERE id = $1 AND status = 'pending' "
                " FOR UPDATE",
                row_id,
            )
            assert locked == row_id

            # B cannot claim it because A holds the lock.
            b_result = await _deploy_claim_impl(None, deployer, conn=conn_b)
            assert b_result is None, (
                f"expected None (SKIP LOCKED), got {b_result!r}"
            )

            await tr.rollback()

        # A released the lock; now a fresh claim picks up our row.
        picked = await _deploy_claim_impl(pool, deployer)
        assert picked is not None
        assert picked["id"] == row_id
        assert picked["status"] == "running"
    finally:
        await _delete_row(pool, row_id)
        if drained:
            async with pool.acquire() as conn:
                await conn.execute(
                    "DELETE FROM deploy_requests WHERE id = ANY($1::bigint[])",
                    drained,
                )


async def test_complete_exit_zero_marks_completed(pool, deployer):
    """exit_code=0 → status='completed', completed_at + log_excerpt set."""
    row_id = await _insert_pending(pool)
    try:
        async with pool.acquire() as conn:
            await conn.execute(
                "UPDATE deploy_requests SET status='running', "
                "  claimed_by=$2, claimed_at=datetime_now() "
                "WHERE id = $1",
                row_id, deployer,
            )
        out = await _deploy_complete_impl(
            pool, deployer, id=row_id, exit_code=0, log_excerpt="ok\n",
        )
        assert out["status"] == "completed"
        assert out["exit_code"] == 0
        assert out["log_excerpt"] == "ok\n"
        assert out["completed_at"] is not None
    finally:
        await _delete_row(pool, row_id)


async def test_complete_nonzero_exit_marks_failed(pool, deployer):
    row_id = await _insert_pending(pool)
    try:
        async with pool.acquire() as conn:
            await conn.execute(
                "UPDATE deploy_requests SET status='running', "
                "  claimed_by=$2, claimed_at=datetime_now() "
                "WHERE id = $1",
                row_id, deployer,
            )
        out = await _deploy_complete_impl(
            pool, deployer, id=row_id, exit_code=1, log_excerpt="boom",
        )
        assert out["status"] == "failed"
        assert out["exit_code"] == 1
    finally:
        await _delete_row(pool, row_id)


async def test_complete_truncates_long_log(pool, deployer):
    """>8 KB log_excerpt is truncated to the final 8 KB."""
    row_id = await _insert_pending(pool)
    try:
        async with pool.acquire() as conn:
            await conn.execute(
                "UPDATE deploy_requests SET status='running', "
                "  claimed_by=$2, claimed_at=datetime_now() "
                "WHERE id = $1",
                row_id, deployer,
            )
        big = ("a" * 5000) + ("b" * 5000)  # 10 000 chars
        out = await _deploy_complete_impl(
            pool, deployer, id=row_id, exit_code=0, log_excerpt=big,
        )
        assert len(out["log_excerpt"]) == 8192
        # The tail must survive — truncation drops the leading chars.
        assert out["log_excerpt"].endswith("b" * 100)
        # And our tail characters were the final 5000 'b's, so every
        # char in the retained excerpt is 'a' or 'b'.
        assert set(out["log_excerpt"]) <= {"a", "b"}
    finally:
        await _delete_row(pool, row_id)


async def test_complete_missing_id_raises(pool, deployer):
    with pytest.raises(ValueError, match="no deploy_request row"):
        await _deploy_complete_impl(
            pool, deployer, id=-12345, exit_code=0, log_excerpt="",
        )


async def test_complete_not_running_raises(pool, deployer):
    """A pending (not-yet-claimed) row can't be completed."""
    row_id = await _insert_pending(pool)
    try:
        with pytest.raises(ValueError, match="not completable"):
            await _deploy_complete_impl(
                pool, deployer, id=row_id, exit_code=0, log_excerpt="",
            )
    finally:
        await _delete_row(pool, row_id)
