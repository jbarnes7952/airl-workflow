"""Tests for force_clean_agent SQL logic.

force_clean_agent sets an agent to idle and updates its active worktrees
to a terminal status (default: 'abandoned', or 'merged' when specified).

DB-gated — skips unless ATC_TEST_DB=1.
"""

from __future__ import annotations

import os
import uuid

import pytest

if os.environ.get("ATC_TEST_DB") != "1":
    pytest.skip(
        "ATC_TEST_DB=1 not set; skipping DB-backed force_clean_agent tests",
        allow_module_level=True,
    )

import asyncpg  # noqa: E402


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
async def director_id(pool):
    """Insert a throwaway Director so FK constraints on parent_identity are satisfied."""
    did = _u("director:test:tuser")
    async with pool.acquire() as conn:
        await conn.execute(
            "INSERT INTO agents (identity, user_id, role, "
            "  status, heartbeat_at, created_at, updated_at) "
            "VALUES ($1, 'default', 'director', 'active', "
            "  datetime_now(), datetime_now(), datetime_now())",
            did,
        )
    yield did
    async with pool.acquire() as conn:
        await conn.execute("DELETE FROM agents WHERE identity=$1", did)


async def _insert_agent(
    conn,
    identity: str,
    role: str,
    parent_identity: str,
    project: str = "test-proj",
    issue_ref: str = "issue-test-1",
    chunk_id: str = "0",
):
    # Worker shape constraint requires project, issue_ref, chunk_id, parent_identity.
    # Supervisor shape requires project + parent_identity.
    await conn.execute(
        "INSERT INTO agents (identity, user_id, role, project, issue_ref, chunk_id, "
        "  parent_identity, status, heartbeat_at, created_at, updated_at) "
        "VALUES ($1, 'default', $2, $3, $4, $5, $6, 'active', "
        "  datetime_now(), datetime_now(), datetime_now())",
        identity, role, project, issue_ref, chunk_id, parent_identity,
    )


async def _insert_worktree(
    conn,
    name: str,
    worker_id: str,
    status: str = "active",
    repo: str = "test-repo",
    issue_ref: str = "issue-1",
):
    await conn.execute(
        "INSERT INTO worktrees (name, user_id, repo, issue_ref, worker_id, status, "
        "  created_at, updated_at) "
        "VALUES ($1, 'default', $2, $3, $4, $5, datetime_now(), datetime_now())",
        name, repo, issue_ref, worker_id, status,
    )


async def _force_clean_agent_sql(
    conn,
    identity: str,
    worktree_status: str = "abandoned",
) -> dict:
    """Simulate the SQL that force_clean_agent would execute."""
    _valid_statuses = {"abandoned", "merged"}
    if worktree_status not in _valid_statuses:
        raise ValueError(
            f"invalid worktree_status {worktree_status!r}; "
            f"must be one of {sorted(_valid_statuses)}"
        )
    row = await conn.fetchrow(
        "UPDATE agents SET status='idle', updated_at=datetime_now() "
        "WHERE identity=$1 RETURNING identity, role, status, updated_at;",
        identity,
    )
    if row is None:
        raise ValueError(f"no agent with identity {identity!r}")
    await conn.execute(
        "UPDATE worktrees SET status=$1, updated_at=datetime_now() "
        "WHERE worker_id=$2 AND status='active';",
        worktree_status, identity,
    )
    return dict(row)


# ──────────────────────────────────────────────────────────────────────────────
# force_clean_agent tests
# ──────────────────────────────────────────────────────────────────────────────


async def test_force_clean_agent_sets_agent_idle(pool, director_id):
    """force_clean_agent sets the agent status to idle and returns the row."""
    worker_id = _u("worker:test:tuser")
    async with pool.acquire() as conn:
        await _insert_agent(conn, worker_id, "worker", parent_identity=director_id)
        try:
            result = await _force_clean_agent_sql(conn, worker_id)
            assert result["identity"] == worker_id
            assert result["status"] == "idle"
            # Verify persisted in DB
            status = await conn.fetchval(
                "SELECT status FROM agents WHERE identity=$1", worker_id
            )
            assert status == "idle"
        finally:
            await conn.execute("DELETE FROM agents WHERE identity=$1", worker_id)


async def test_force_clean_agent_sets_worktrees_abandoned_by_default(pool, director_id):
    """force_clean_agent marks active worktrees as abandoned when no status given."""
    worker_id = _u("worker:test:tuser")
    wt_name = _u("wt/active")
    async with pool.acquire() as conn:
        await _insert_agent(conn, worker_id, "worker", parent_identity=director_id)
        await _insert_worktree(conn, wt_name, worker_id, status="active")
        try:
            await _force_clean_agent_sql(conn, worker_id)
            wt_status = await conn.fetchval(
                "SELECT status FROM worktrees WHERE name=$1 AND user_id='default'",
                wt_name,
            )
            assert wt_status == "abandoned"
        finally:
            await conn.execute(
                "DELETE FROM worktrees WHERE name=$1 AND user_id='default'", wt_name
            )
            await conn.execute("DELETE FROM agents WHERE identity=$1", worker_id)


async def test_force_clean_agent_sets_worktrees_merged_when_requested(pool, director_id):
    """force_clean_agent marks active worktrees as merged when worktree_status='merged'."""
    worker_id = _u("worker:test:tuser")
    wt_name = _u("wt/active")
    async with pool.acquire() as conn:
        await _insert_agent(conn, worker_id, "worker", parent_identity=director_id)
        await _insert_worktree(conn, wt_name, worker_id, status="active")
        try:
            await _force_clean_agent_sql(conn, worker_id, worktree_status="merged")
            wt_status = await conn.fetchval(
                "SELECT status FROM worktrees WHERE name=$1 AND user_id='default'",
                wt_name,
            )
            assert wt_status == "merged"
        finally:
            await conn.execute(
                "DELETE FROM worktrees WHERE name=$1 AND user_id='default'", wt_name
            )
            await conn.execute("DELETE FROM agents WHERE identity=$1", worker_id)


async def test_force_clean_agent_skips_terminal_worktrees(pool, director_id):
    """force_clean_agent skips worktrees already in merged or abandoned state."""
    worker_id = _u("worker:test:tuser")
    wt_merged = _u("wt/merged")
    wt_abandoned = _u("wt/abandoned")
    async with pool.acquire() as conn:
        await _insert_agent(conn, worker_id, "worker", parent_identity=director_id)
        await _insert_worktree(conn, wt_merged, worker_id, status="merged")
        await _insert_worktree(conn, wt_abandoned, worker_id, status="abandoned")
        try:
            await _force_clean_agent_sql(conn, worker_id)
            # Both should remain unchanged
            merged_status = await conn.fetchval(
                "SELECT status FROM worktrees WHERE name=$1 AND user_id='default'",
                wt_merged,
            )
            abandoned_status = await conn.fetchval(
                "SELECT status FROM worktrees WHERE name=$1 AND user_id='default'",
                wt_abandoned,
            )
            assert merged_status == "merged"
            assert abandoned_status == "abandoned"
        finally:
            for name in (wt_merged, wt_abandoned):
                await conn.execute(
                    "DELETE FROM worktrees WHERE name=$1 AND user_id='default'", name
                )
            await conn.execute("DELETE FROM agents WHERE identity=$1", worker_id)


async def test_force_clean_agent_raises_for_unknown_identity(pool):
    """force_clean_agent raises ValueError when identity does not exist."""
    ghost_id = _u("worker:test:ghost")
    async with pool.acquire() as conn:
        with pytest.raises(ValueError, match="no agent with identity"):
            await _force_clean_agent_sql(conn, ghost_id)


async def test_force_clean_agent_raises_for_invalid_worktree_status(pool, director_id):
    """force_clean_agent raises ValueError for an unrecognised worktree_status."""
    worker_id = _u("worker:test:tuser")
    async with pool.acquire() as conn:
        await _insert_agent(conn, worker_id, "worker", parent_identity=director_id)
        try:
            with pytest.raises(ValueError, match="invalid worktree_status"):
                await _force_clean_agent_sql(conn, worker_id, worktree_status="deleted")
        finally:
            await conn.execute("DELETE FROM agents WHERE identity=$1", worker_id)
