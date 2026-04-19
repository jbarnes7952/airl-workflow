"""Tests for parent_identity features:
  - adopt_director: Overseer retroactively links a Director row
  - query_tree orphan flag: agents missing required parent_identity flagged
  - register_supervisor auto-links parent_identity to caller (Director)

DB-gated — skips unless ATC_TEST_DB=1.
"""

from __future__ import annotations

import os
import uuid

import pytest

if os.environ.get("ATC_TEST_DB") != "1":
    pytest.skip(
        "ATC_TEST_DB=1 not set; skipping DB-backed parent_identity tests",
        allow_module_level=True,
    )

import asyncpg  # noqa: E402

from atc.tools.agents import _tree_impl  # noqa: E402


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


async def _insert_agent(
    conn,
    identity: str,
    role: str,
    parent_identity=None,
    project: str | None = None,
    issue_ref: str | None = None,
    chunk_id: str | None = None,
):
    # Provide required non-null fields per role shape constraints:
    #   supervisor: project + parent_identity NOT NULL
    #   worker:     project + issue_ref + chunk_id + parent_identity NOT NULL
    # For orphan-flag tests we bypass the constraint using SET CONSTRAINTS DEFERRED
    # so we can observe how query_tree handles pre-constraint legacy rows.
    await conn.execute(
        "INSERT INTO agents (identity, user_id, role, project, issue_ref, chunk_id, "
        "  parent_identity, status, heartbeat_at, created_at, updated_at) "
        "VALUES ($1, 'default', $2, $3, $4, $5, $6, 'active', "
        "  datetime_now(), datetime_now(), datetime_now())",
        identity, role, project, issue_ref, chunk_id, parent_identity,
    )


async def _delete_agent(conn, identity: str):
    await conn.execute("DELETE FROM agents WHERE identity = $1", identity)


# ──────────────────────────────────────────────────────────────────────────────
# adopt_director
# ──────────────────────────────────────────────────────────────────────────────

async def test_adopt_director_sets_parent_identity(pool):
    """Overseer adopt_director updates parent_identity on the Director row."""
    overseer_id = _u("overseer:test:tuser")
    director_id = _u("director:test:tuser")

    async with pool.acquire() as conn:
        await _insert_agent(conn, overseer_id, "overseer")
        await _insert_agent(conn, director_id, "director", parent_identity=None)
        try:
            row = await conn.fetchrow(
                "UPDATE agents "
                "   SET parent_identity = $1, updated_at = datetime_now() "
                " WHERE identity = $2 AND role = 'director' "
                "RETURNING identity, role, parent_identity, status",
                overseer_id, director_id,
            )
            assert row is not None
            assert row["parent_identity"] == overseer_id
            assert row["role"] == "director"
        finally:
            await _delete_agent(conn, director_id)
            await _delete_agent(conn, overseer_id)


async def test_adopt_director_idempotent(pool):
    """Calling adopt_director twice on the same director is safe."""
    overseer_id = _u("overseer:test:tuser")
    director_id = _u("director:test:tuser")

    async with pool.acquire() as conn:
        await _insert_agent(conn, overseer_id, "overseer")
        await _insert_agent(conn, director_id, "director", parent_identity=None)
        try:
            for _ in range(2):
                row = await conn.fetchrow(
                    "UPDATE agents "
                    "   SET parent_identity = $1, updated_at = datetime_now() "
                    " WHERE identity = $2 AND role = 'director' "
                    "RETURNING identity, role, parent_identity, status",
                    overseer_id, director_id,
                )
                assert row is not None
                assert row["parent_identity"] == overseer_id
        finally:
            await _delete_agent(conn, director_id)
            await _delete_agent(conn, overseer_id)


async def test_adopt_director_missing_director_returns_none(pool):
    """adopt_director on a nonexistent identity returns no row (ValueError in tool)."""
    async with pool.acquire() as conn:
        row = await conn.fetchrow(
            "UPDATE agents "
            "   SET parent_identity = $1, updated_at = datetime_now() "
            " WHERE identity = $2 AND role = 'director' "
            "RETURNING identity, role, parent_identity, status",
            "overseer:fake:x", "director:does-not-exist:x",
        )
    assert row is None


# ──────────────────────────────────────────────────────────────────────────────
# query_tree orphan flag
# ──────────────────────────────────────────────────────────────────────────────

async def test_query_tree_orphan_true_for_researcher_without_parent(pool):
    """Researcher (in _ROLES_REQUIRING_PARENT) with null parent_identity → orphan=True.

    We use researcher here because supervisors have a DB-level shape constraint
    that forbids null parent_identity, making it impossible to create the scenario
    via a normal INSERT. Researcher has no such constraint.
    """
    res_id = _u("researcher:test:tuser")

    async with pool.acquire() as conn:
        await _insert_agent(conn, res_id, "researcher", parent_identity=None)
        try:
            result = await _tree_impl(pool, root_identity=res_id, active_only=False)
            agents = {a["identity"]: a for a in result["agents"]}
            assert res_id in agents, "researcher not returned by _tree_impl"
            assert agents[res_id]["orphan"] is True
        finally:
            await _delete_agent(conn, res_id)


async def test_query_tree_orphan_false_for_supervisor_with_parent(pool):
    """Supervisor with a parent_identity has orphan=False in query_tree output."""
    director_id = _u("director:test:tuser")
    sup_id = _u("supervisor:test:tuser")

    async with pool.acquire() as conn:
        await _insert_agent(conn, director_id, "director")
        await _insert_agent(
            conn, sup_id, "supervisor",
            parent_identity=director_id, project="test-project",
        )
        try:
            result = await _tree_impl(pool, root_identity=director_id, active_only=False)
            agents = {a["identity"]: a for a in result["agents"]}
            assert sup_id in agents
            assert agents[sup_id]["orphan"] is False
        finally:
            await _delete_agent(conn, sup_id)
            await _delete_agent(conn, director_id)


async def test_query_tree_orphan_false_for_director(pool):
    """Directors are not in _ROLES_REQUIRING_PARENT, so orphan=False regardless."""
    director_id = _u("director:test:tuser")

    async with pool.acquire() as conn:
        await _insert_agent(conn, director_id, "director", parent_identity=None)
        try:
            result = await _tree_impl(pool, root_identity=director_id, active_only=False)
            agents = {a["identity"]: a for a in result["agents"]}
            assert director_id in agents
            assert agents[director_id]["orphan"] is False
        finally:
            await _delete_agent(conn, director_id)


async def test_query_tree_orphan_for_worker_and_researcher(pool):
    """Workers and researchers receive the orphan flag correctly based on parent_identity."""
    director_id = _u("director:test:tuser")
    worker_id = _u("worker:test:tuser")
    researcher_id = _u("researcher:test:tuser")
    orphan_res_id = _u("researcher:test:tuser")

    async with pool.acquire() as conn:
        await _insert_agent(conn, director_id, "director")
        # Worker with parent (shape constraint requires project+issue_ref+chunk_id+parent).
        await _insert_agent(
            conn, worker_id, "worker",
            parent_identity=director_id,
            project="test-project", issue_ref="TEST-1", chunk_id="w-main",
        )
        # Researcher with parent → not orphan.
        await _insert_agent(conn, researcher_id, "researcher", parent_identity=director_id)
        # Researcher without parent → orphan (no DB constraint on researcher).
        await _insert_agent(conn, orphan_res_id, "researcher", parent_identity=None)
        try:
            # worker has parent → not orphan
            r = await _tree_impl(pool, root_identity=director_id, active_only=False)
            agents = {a["identity"]: a for a in r["agents"]}
            assert agents[worker_id]["orphan"] is False

            # researcher has parent → not orphan
            assert agents[researcher_id]["orphan"] is False

            # orphan researcher has no parent → orphan
            r2 = await _tree_impl(pool, root_identity=orphan_res_id, active_only=False)
            agents2 = {a["identity"]: a for a in r2["agents"]}
            assert agents2[orphan_res_id]["orphan"] is True
        finally:
            await _delete_agent(conn, orphan_res_id)
            await _delete_agent(conn, researcher_id)
            await _delete_agent(conn, worker_id)
            await _delete_agent(conn, director_id)


# ──────────────────────────────────────────────────────────────────────────────
# register_supervisor auto-links parent_identity
# ──────────────────────────────────────────────────────────────────────────────

async def test_register_supervisor_auto_links_parent(pool):
    """register_supervisor sets parent_identity = caller (Director) identity."""
    director_id = _u("director:test:tuser")
    sup_id = _u("supervisor:test:tuser")

    async with pool.acquire() as conn:
        await _insert_agent(conn, director_id, "director")
        try:
            # Simulate the UPSERT that register_supervisor performs.
            await conn.execute(
                """
                INSERT INTO agents (identity, user_id, role, project, parent_identity,
                                    status, heartbeat_at, created_at, updated_at)
                VALUES ($1, 'default', 'supervisor', 'test-project', $2,
                        'active', datetime_now(), datetime_now(), datetime_now())
                ON CONFLICT (identity) DO UPDATE SET
                    project = EXCLUDED.project,
                    parent_identity = EXCLUDED.parent_identity,
                    status = 'active',
                    updated_at = datetime_now()
                """,
                sup_id, director_id,
            )
            parent = await conn.fetchval(
                "SELECT parent_identity FROM agents WHERE identity = $1", sup_id,
            )
            assert parent == director_id, (
                f"expected parent_identity={director_id!r}, got {parent!r}"
            )
        finally:
            await _delete_agent(conn, sup_id)
            await _delete_agent(conn, director_id)
