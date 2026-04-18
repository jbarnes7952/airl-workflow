"""Tests for merge_approved closing the issue_queue row.

Covers `issue-atc-merge-closes-queue-row`: when the Merger records a
successful merge, the corresponding `issue_queue` row (which was
`assigned` while the Worker was running, or still `queued` if the Worker
finished before intake caught up) must transition to `completed`. The
v2 bug was that we only flipped `approval_specs.merge_status='merged'`
and left the queue row stale.

DB-backed — the whole module skips unless `ATC_TEST_DB=1`.
"""

from __future__ import annotations

import os
import uuid

import pytest

if os.environ.get("ATC_TEST_DB") != "1":
    pytest.skip(
        "ATC_TEST_DB=1 not set; skipping DB-backed merge_approved tests",
        allow_module_level=True,
    )

import asyncpg  # noqa: E402

from atc.tools.approvals import _merge_approved_impl  # noqa: E402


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
async def fixture(pool):
    """Seed the minimum rows merge_approved_impl reads.

    Returns dict with ids the test needs, and tears down on exit.
    """
    merger = _u("merger:atc:tuser")
    worker = _u("worker:atc:tuser")
    spec_id = _u("APPR")
    issue_ref = _u("ISSUE")
    worktree = _u("worker:atc:tuser/issue")
    project = "atc-test"

    director = _u("director:atc:tuser")
    supervisor = _u("supervisor:atc:tuser")
    async with pool.acquire() as conn:
        await conn.execute(
            "INSERT INTO agents (identity, user_id, role, status, "
            "  heartbeat_at, created_at, updated_at) "
            "VALUES ($1, 'default', 'director', 'active', "
            "  datetime_now(), datetime_now(), datetime_now())",
            director,
        )
        await conn.execute(
            "INSERT INTO agents (identity, user_id, role, status, "
            "  project, parent_identity, "
            "  heartbeat_at, created_at, updated_at) "
            "VALUES ($1, 'default', 'supervisor', 'active', "
            "  $2, $3, datetime_now(), datetime_now(), datetime_now())",
            supervisor, project, director,
        )
        await conn.execute(
            "INSERT INTO agents (identity, user_id, role, status, "
            "  heartbeat_at, created_at, updated_at) "
            "VALUES ($1, 'default', 'merger', 'active', "
            "  datetime_now(), datetime_now(), datetime_now())",
            merger,
        )
        await conn.execute(
            "INSERT INTO agents (identity, user_id, role, status, "
            "  project, issue_ref, chunk_id, parent_identity, "
            "  heartbeat_at, created_at, updated_at) "
            "VALUES ($1, 'default', 'worker', 'idle', $2, $3, '0', $4, "
            "  datetime_now(), datetime_now(), datetime_now())",
            worker, project, issue_ref, supervisor,
        )
        await conn.execute(
            "INSERT INTO worktrees (name, user_id, repo, issue_ref, "
            "  worker_id, status) "
            "VALUES ($1, 'default', $2, $3, $4, 'submitted')",
            worktree, project, issue_ref, worker,
        )
        issue_id = await conn.fetchval(
            "INSERT INTO issue_queue (project, issue_ref, creator_id, "
            "  title, status) "
            "VALUES ($1, $2, 'default', 'test issue', 'assigned') "
            "RETURNING id",
            project, issue_ref,
        )
        await conn.execute(
            "INSERT INTO approval_specs (spec_id, project, repo, worker_id, "
            "  issue_ref, worktree, summary, test_results, critic_status, "
            "  merge_status, approver_signed_off, user_id) "
            "VALUES ($1, $2, $2, $3, $4, $5, 'sum', 'ok', 'approved', "
            "  'pending', 1, 'default')",
            spec_id, project, worker, issue_ref, worktree,
        )

    yield {
        "merger": merger,
        "worker": worker,
        "spec_id": spec_id,
        "issue_ref": issue_ref,
        "issue_id": issue_id,
        "worktree": worktree,
        "project": project,
    }

    async with pool.acquire() as conn:
        await conn.execute(
            "DELETE FROM audit_log WHERE target = $1 OR actor = $2",
            spec_id, merger,
        )
        await conn.execute(
            "DELETE FROM agent_events WHERE from_identity = $1", merger,
        )
        await conn.execute(
            "DELETE FROM approval_specs WHERE spec_id = $1", spec_id,
        )
        await conn.execute(
            "DELETE FROM issue_queue WHERE id = $1", issue_id,
        )
        await conn.execute(
            "DELETE FROM worktrees WHERE name = $1", worktree,
        )
        await conn.execute(
            "DELETE FROM agents WHERE identity = ANY($1::text[])",
            [worker, supervisor, merger, director],
        )


async def test_merge_approved_closes_queue_row(pool, fixture):
    """Happy path: assigned queue row transitions to completed, and the
    returned dict carries the closed row's id."""
    out = await _merge_approved_impl(
        pool, fixture["merger"], fixture["spec_id"],
        merge_commit_sha="deadbeef",
    )

    assert out["merge_status"] == "merged"
    assert out["queue_row_closed"] == fixture["issue_id"]

    async with pool.acquire() as conn:
        status = await conn.fetchval(
            "SELECT status FROM issue_queue WHERE id = $1",
            fixture["issue_id"],
        )
    assert status == "completed"


async def test_merge_approved_without_matching_queue_row(pool, fixture):
    """If the queue row was already completed/cancelled (or never existed),
    merge_approved still succeeds — queue_row_closed is None, merge
    proceeds, approval_spec flips to merged."""
    async with pool.acquire() as conn:
        await conn.execute(
            "UPDATE issue_queue SET status='completed' WHERE id = $1",
            fixture["issue_id"],
        )

    out = await _merge_approved_impl(
        pool, fixture["merger"], fixture["spec_id"],
    )

    assert out["merge_status"] == "merged"
    assert out["queue_row_closed"] is None

    async with pool.acquire() as conn:
        status = await conn.fetchval(
            "SELECT status FROM issue_queue WHERE id = $1",
            fixture["issue_id"],
        )
    assert status == "completed"
