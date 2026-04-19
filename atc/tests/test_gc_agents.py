"""DB-gated tests for the gc_agents GC logic.

Runs against a real Postgres instance. Skip when ATC_TEST_DB is unset.
"""
import asyncio
import os
import pytest
import asyncpg

pytestmark = pytest.mark.asyncio

_SKIP = not os.environ.get("ATC_TEST_DB")


@pytest.fixture
async def pool():
    p = await asyncpg.create_pool(
        host=os.environ.get("PGHOST", "127.0.0.1"),
        port=int(os.environ.get("PGPORT", "5433")),
        user=os.environ.get("PGUSER", "atc"),
        password=os.environ.get("PGPASSWORD", "atcpassword"),
        database=os.environ.get("PGDATABASE", "atc_test"),
        min_size=1,
        max_size=3,
    )
    try:
        yield p
    finally:
        await p.close()


async def _insert_agent(conn, identity, status, age_seconds):
    """Insert a researcher agent with updated_at set age_seconds in the past."""
    await conn.execute(
        """
        INSERT INTO agents (identity, user_id, role, status, updated_at, created_at)
        VALUES ($1, 'test', 'researcher', $2,
                (now() AT TIME ZONE 'UTC') - ($3 * INTERVAL '1 second'),
                (now() AT TIME ZONE 'UTC') - ($3 * INTERVAL '1 second'))
        ON CONFLICT (identity) DO UPDATE
           SET status = EXCLUDED.status,
               updated_at = EXCLUDED.updated_at
        """,
        identity, status, age_seconds,
    )


async def _gc_sql(conn, ttl_sec):
    """Run the gc_agents SELECT + DELETE logic directly."""
    expired = await conn.fetch(
        f"""
        SELECT identity FROM agents
         WHERE status = 'idle'
           AND updated_at::timestamp
               < (now() AT TIME ZONE 'UTC') - INTERVAL '{ttl_sec} seconds'
        """,
    )
    if expired:
        identities = [r["identity"] for r in expired]
        await conn.execute(
            "DELETE FROM ephemeral_tokens WHERE identity = ANY($1)", identities
        )
        await conn.execute(
            "DELETE FROM agents WHERE identity = ANY($1)", identities
        )
    return [r["identity"] for r in expired]


@pytest.mark.skipif(_SKIP, reason="ATC_TEST_DB not set")
async def test_gc_deletes_expired_idle_agent(pool):
    identity = "worker:gc-test:expired:01"
    async with pool.acquire() as conn:
        await _insert_agent(conn, identity, "idle", 90000)  # 25h old
        deleted = await _gc_sql(conn, ttl_sec=86400)
        assert identity in deleted
        row = await conn.fetchrow("SELECT 1 FROM agents WHERE identity=$1", identity)
        assert row is None
        # cleanup
        await conn.execute("DELETE FROM agents WHERE identity=$1", identity)


@pytest.mark.skipif(_SKIP, reason="ATC_TEST_DB not set")
async def test_gc_skips_active_agent(pool):
    identity = "worker:gc-test:active:01"
    async with pool.acquire() as conn:
        await _insert_agent(conn, identity, "active", 90000)
        deleted = await _gc_sql(conn, ttl_sec=86400)
        assert identity not in deleted
        row = await conn.fetchrow("SELECT 1 FROM agents WHERE identity=$1", identity)
        assert row is not None
        # cleanup
        await conn.execute("DELETE FROM agents WHERE identity=$1", identity)


@pytest.mark.skipif(_SKIP, reason="ATC_TEST_DB not set")
async def test_gc_skips_idle_agent_within_ttl(pool):
    identity = "worker:gc-test:fresh:01"
    async with pool.acquire() as conn:
        await _insert_agent(conn, identity, "idle", 60)  # 1 min old
        deleted = await _gc_sql(conn, ttl_sec=86400)
        assert identity not in deleted
        row = await conn.fetchrow("SELECT 1 FROM agents WHERE identity=$1", identity)
        assert row is not None
        # cleanup
        await conn.execute("DELETE FROM agents WHERE identity=$1", identity)


@pytest.mark.skipif(_SKIP, reason="ATC_TEST_DB not set")
async def test_gc_deletes_associated_tokens(pool):
    identity = "worker:gc-test:tokens:01"
    async with pool.acquire() as conn:
        await _insert_agent(conn, identity, "idle", 90000)
        # insert an ephemeral token for this agent
        await conn.execute(
            """
            INSERT INTO ephemeral_tokens (token, identity, role, parent_identity, expires_at)
            VALUES ('gc-test-tok-01', $1, 'researcher', 'system:gc-test', now() + INTERVAL '1 hour')
            ON CONFLICT DO NOTHING
            """,
            identity,
        )
        deleted = await _gc_sql(conn, ttl_sec=86400)
        assert identity in deleted
        tok = await conn.fetchrow(
            "SELECT 1 FROM ephemeral_tokens WHERE identity=$1", identity
        )
        assert tok is None
        # cleanup
        await conn.execute("DELETE FROM agents WHERE identity=$1", identity)
