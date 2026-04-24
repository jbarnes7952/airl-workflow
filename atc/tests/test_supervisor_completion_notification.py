"""Tests for supervisor completion notification and deployer config sync.

DB-backed tests (skip unless ATC_TEST_DB=1):
  - unregistering a child agent inserts an agent_completed event for its parent
  - unregistering an agent with no parent (e.g. Director) does NOT insert event

Pure-unit tests (always run):
  - _sync_config copies new/changed YAML files and skips identical ones
  - _sync_config raises RuntimeError (not silently failing) when a copy fails
"""

from __future__ import annotations

import json
import os
import tempfile
import uuid

import pytest

# ─────────── Pure unit tests for _sync_config (always run) ───────────


def test_sync_config_copies_new_file():
    from atc.deployer import _sync_config

    with tempfile.TemporaryDirectory() as src, tempfile.TemporaryDirectory() as dst:
        with open(os.path.join(src, "repos.yaml"), "w") as f:
            f.write("repos:\n  - name: testrepo\n")

        lines = _sync_config(src, dst)

        dst_file = os.path.join(dst, "repos.yaml")
        assert os.path.isfile(dst_file)
        with open(dst_file) as f:
            assert "testrepo" in f.read()
        assert any("copied" in ln for ln in lines)


def test_sync_config_skips_identical_file():
    from atc.deployer import _sync_config

    content = "repos:\n  - name: unchanged\n"
    with tempfile.TemporaryDirectory() as src, tempfile.TemporaryDirectory() as dst:
        for d in (src, dst):
            with open(os.path.join(d, "repos.yaml"), "w") as f:
                f.write(content)

        lines = _sync_config(src, dst)

        assert any("unchanged" in ln for ln in lines)
        assert not any("copied" in ln for ln in lines)


def test_sync_config_copies_changed_file():
    from atc.deployer import _sync_config

    with tempfile.TemporaryDirectory() as src, tempfile.TemporaryDirectory() as dst:
        with open(os.path.join(src, "repos.yaml"), "w") as f:
            f.write("version: 2\n")
        with open(os.path.join(dst, "repos.yaml"), "w") as f:
            f.write("version: 1\n")

        lines = _sync_config(src, dst)

        assert any("copied" in ln for ln in lines)
        with open(os.path.join(dst, "repos.yaml")) as f:
            assert "version: 2" in f.read()


def test_sync_config_raises_on_unwritable_dst():
    from atc.deployer import _sync_config

    with tempfile.TemporaryDirectory() as src:
        with open(os.path.join(src, "repos.yaml"), "w") as f:
            f.write("data: yes\n")

        with pytest.raises(RuntimeError, match="config sync failed"):
            _sync_config(src, "/nonexistent/path/that/cannot/exist")


# ─────────── DB-backed tests (skip unless ATC_TEST_DB=1) ───────────

_DB_REQUIRED = pytest.mark.skipif(
    os.environ.get("ATC_TEST_DB") != "1",
    reason="ATC_TEST_DB=1 not set; skipping DB-backed completion-notification tests",
)


@pytest.fixture
async def pool():
    if os.environ.get("ATC_TEST_DB") != "1":
        pytest.skip("ATC_TEST_DB=1 required")
    import asyncpg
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
async def cleanup_agents(pool):
    inserted: list[str] = []
    yield inserted
    if inserted:
        import asyncpg
        async with pool.acquire() as conn:
            for identity in reversed(inserted):
                await conn.execute(
                    "DELETE FROM agents WHERE identity = $1", identity
                )


async def _insert_agent(
    conn,
    identity: str,
    role: str,
    project: str | None = None,
    parent_identity: str | None = None,
) -> None:
    await conn.execute(
        """
        INSERT INTO agents (identity, user_id, role, project, parent_identity,
                            status, heartbeat_at, created_at, updated_at)
        VALUES ($1, 'default', $2, $3, $4,
                'active', datetime_now(), datetime_now(), datetime_now())
        ON CONFLICT (identity) DO UPDATE SET
            status = 'active',
            parent_identity = EXCLUDED.parent_identity,
            updated_at = datetime_now()
        """,
        identity, role, project, parent_identity,
    )


@_DB_REQUIRED
async def test_unregister_child_fires_agent_completed_event(pool, cleanup_agents):
    from atc.tools.agents import _unregister

    parent_id = f"director:workflow:test:{uuid.uuid4().hex[:6]}"
    child_id  = f"supervisor:testproject:test:{uuid.uuid4().hex[:6]}"
    cleanup_agents.extend([child_id, parent_id])

    async with pool.acquire() as conn:
        await _insert_agent(conn, parent_id, "director")
        await _insert_agent(conn, child_id, "supervisor", project="testproject",
                            parent_identity=parent_id)

        await _unregister(conn, child_id, child_id)

        row = await conn.fetchrow(
            """
            SELECT event_type, from_identity, to_identity, payload
              FROM agent_events
             WHERE to_identity = $1
               AND from_identity = $2
               AND event_type = 'agent_completed'
               AND status = 'pending'
             ORDER BY created_at DESC
             LIMIT 1
            """,
            parent_id, child_id,
        )
        assert row is not None, "expected agent_completed event for parent"
        assert row["event_type"] == "agent_completed"

        payload = json.loads(row["payload"])
        assert payload["role"] == "supervisor"
        assert payload["project"] == "testproject"
        assert payload["final_status"] == "idle"
        assert "tokens_in" in payload
        assert "tokens_out" in payload
        assert "turns" in payload

        await conn.execute(
            "DELETE FROM agent_events WHERE from_identity=$1 AND to_identity=$2",
            child_id, parent_id,
        )


@_DB_REQUIRED
async def test_unregister_director_no_agent_completed_event(pool, cleanup_agents):
    from atc.tools.agents import _unregister

    director_id = f"director:workflow:test:{uuid.uuid4().hex[:6]}"
    cleanup_agents.append(director_id)

    async with pool.acquire() as conn:
        await _insert_agent(conn, director_id, "director")

        before_count = await conn.fetchval(
            "SELECT COUNT(*) FROM agent_events WHERE from_identity = $1",
            director_id,
        )
        await _unregister(conn, director_id, director_id)
        after_count = await conn.fetchval(
            "SELECT COUNT(*) FROM agent_events WHERE from_identity = $1",
            director_id,
        )

    assert after_count == before_count, (
        "Director unregister must not emit agent_completed (no parent)"
    )
