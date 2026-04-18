"""Tests for close_queue_row + reconcile_queue.

Covers `issue-atc-close-queue-row-tool`: Director tools to close stale
queued/assigned rows whose commits already landed on main (i.e. the
out-of-band merge path that skips `merge_approved`). Single-row close
and batch reconcile share a SQL shape — we exercise both impls.

DB-backed — the whole module skips unless `ATC_TEST_DB=1`.
"""

from __future__ import annotations

import os
import uuid

import pytest

if os.environ.get("ATC_TEST_DB") != "1":
    pytest.skip(
        "ATC_TEST_DB=1 not set; skipping DB-backed close_queue_row tests",
        allow_module_level=True,
    )

import asyncpg  # noqa: E402

from atc.tools.queue import (  # noqa: E402
    _close_queue_row_impl,
    _reconcile_queue_impl,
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
async def director(pool):
    """Seed a minimal director row; delete on teardown."""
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
        await conn.execute(
            "DELETE FROM audit_log WHERE actor = $1", identity,
        )
        await conn.execute(
            "DELETE FROM agents WHERE identity = $1", identity,
        )


async def _mk_queue_row(pool, project: str, issue_ref: str, status: str = "queued"):
    async with pool.acquire() as conn:
        return await conn.fetchval(
            "INSERT INTO issue_queue (project, issue_ref, creator_id, "
            "  title, status) "
            "VALUES ($1, $2, 'default', 'test', $3) RETURNING id",
            project, issue_ref, status,
        )


async def _delete_queue_row(pool, row_id: int) -> None:
    async with pool.acquire() as conn:
        await conn.execute("DELETE FROM issue_queue WHERE id = $1", row_id)


async def test_close_queue_row_happy_path(pool, director):
    """assigned row → completed; returned row id matches."""
    project = _u("proj")
    issue_ref = _u("ISSUE")
    row_id = await _mk_queue_row(pool, project, issue_ref, status="assigned")
    try:
        out = await _close_queue_row_impl(
            pool, director, issue_ref=issue_ref, project=project,
        )
        assert out["count"] == 1
        assert out["closed"][0]["id"] == row_id
        assert out["closed"][0]["status"] == "completed"

        async with pool.acquire() as conn:
            status = await conn.fetchval(
                "SELECT status FROM issue_queue WHERE id = $1", row_id,
            )
        assert status == "completed"
    finally:
        await _delete_queue_row(pool, row_id)


async def test_close_queue_row_rejects_terminal(pool, director):
    """Already completed rows cannot be re-closed — raises ValueError."""
    project = _u("proj")
    issue_ref = _u("ISSUE")
    row_id = await _mk_queue_row(pool, project, issue_ref, status="assigned")
    try:
        async with pool.acquire() as conn:
            await conn.execute(
                "UPDATE issue_queue SET status='completed' WHERE id = $1",
                row_id,
            )

        with pytest.raises(ValueError, match="not closable"):
            await _close_queue_row_impl(
                pool, director, issue_ref=issue_ref, project=project,
            )
    finally:
        await _delete_queue_row(pool, row_id)


async def test_close_queue_row_missing_raises(pool, director):
    with pytest.raises(ValueError, match="no queue row"):
        await _close_queue_row_impl(
            pool, director, issue_ref=_u("MISSING"),
        )


async def test_close_queue_row_final_status_cancelled(pool, director):
    project = _u("proj")
    issue_ref = _u("ISSUE")
    row_id = await _mk_queue_row(pool, project, issue_ref, status="queued")
    try:
        out = await _close_queue_row_impl(
            pool, director, issue_ref=issue_ref, project=project,
            final_status="cancelled", reason="abandoning",
        )
        assert out["closed"][0]["status"] == "cancelled"
    finally:
        await _delete_queue_row(pool, row_id)


async def test_close_queue_row_invalid_final_status(pool, director):
    with pytest.raises(ValueError, match="must be 'completed' or 'cancelled'"):
        await _close_queue_row_impl(
            pool, director, issue_ref="anything", final_status="done",
        )


async def test_reconcile_queue_batch(pool, director):
    """Mix of closable, already-terminal, and missing refs.
    Closable go into `closed`; others into `skipped` with a reason."""
    project = _u("proj")
    r_closable_a = _u("ISSUE-a")
    r_closable_b = _u("ISSUE-b")
    r_already_complete = _u("ISSUE-c")
    r_missing = _u("ISSUE-missing")

    id_a = await _mk_queue_row(pool, project, r_closable_a, "queued")
    id_b = await _mk_queue_row(pool, project, r_closable_b, "assigned")
    id_c = await _mk_queue_row(pool, project, r_already_complete, "queued")
    try:
        async with pool.acquire() as conn:
            await conn.execute(
                "UPDATE issue_queue SET status='completed' WHERE id = $1",
                id_c,
            )

        out = await _reconcile_queue_impl(
            pool, director,
            issue_refs=[r_closable_a, r_already_complete, r_missing, r_closable_b],
            project=project,
        )

        closed_refs = {r["issue_ref"] for r in out["closed"]}
        assert closed_refs == {r_closable_a, r_closable_b}
        assert out["count"] == 2

        skipped_by_ref = {s["issue_ref"]: s["reason"] for s in out["skipped"]}
        assert skipped_by_ref[r_already_complete] == "already_completed"
        assert skipped_by_ref[r_missing] == "missing"

        async with pool.acquire() as conn:
            for row_id in (id_a, id_b):
                status = await conn.fetchval(
                    "SELECT status FROM issue_queue WHERE id = $1", row_id,
                )
                assert status == "completed"
    finally:
        for row_id in (id_a, id_b, id_c):
            await _delete_queue_row(pool, row_id)


async def test_reconcile_queue_empty(pool, director):
    """Empty batch is a no-op — doesn't write audit_log."""
    out = await _reconcile_queue_impl(pool, director, issue_refs=[])
    assert out["count"] == 0
    assert out["closed"] == []
    assert out["skipped"] == []
