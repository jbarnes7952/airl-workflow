"""Smoke + DB-gated tests for `POST /agent_usage`.

Three no-DB smoke tests pin:
1. `/agent_usage` is mounted at POST.
2. Missing `Authorization` → 401 (fail-closed — the hook's token can
   disappear if rotated out from under it, and we want the POST to
   error visibly rather than silently succeed).
3. `pool=None` (daemon still starting) → 503, not a 500 crash that
   would bubble as a scary error in the agent's transcript.

One DB-gated test exercises the real handler against Postgres and
proves dedup: posting the same `turn_uuid` twice inserts one row and
increments the agent's denorm counters exactly once.

No-DB smokes build the Starlette app in-process and hit it via
TestClient without a `with` block (lifespan skipped, no PG needed).
"""

from __future__ import annotations

import json
import os
import tempfile
from pathlib import Path

from starlette.testclient import TestClient


def _build_app_with_tokens(tokens: dict[str, dict[str, str]]):
    tmp = Path(tempfile.mkdtemp(prefix="atc-test-usage."))
    tokens_file = tmp / "tokens.json"
    tokens_file.write_text(json.dumps(tokens))
    os.environ["ATC_TOKENS_FILE"] = str(tokens_file)

    from atc.server import build_app, state

    state.pool = None
    return build_app()


def test_agent_usage_route_is_mounted():
    app = _build_app_with_tokens({
        "t-director": {
            "identity": "director:workflow:test:01",
            "role": "director",
            "parent": None,
        },
    })
    paths = {getattr(r, "path", None) for r in app.routes}
    assert "/agent_usage" in paths


def test_agent_usage_rejects_missing_bearer():
    app = _build_app_with_tokens({
        "t-director": {
            "identity": "director:workflow:test:01",
            "role": "director",
            "parent": None,
        },
    })
    client = TestClient(app)
    r = client.post("/agent_usage", json={"turn_uuid": "abc"})
    assert r.status_code == 401


def test_agent_usage_returns_503_when_pool_unavailable():
    app = _build_app_with_tokens({
        "t-director": {
            "identity": "director:workflow:test:01",
            "role": "director",
            "parent": None,
        },
    })
    client = TestClient(app)
    r = client.post(
        "/agent_usage",
        headers={"Authorization": "Bearer t-director"},
        json={"turn_uuid": "abc", "input_tokens": 1, "output_tokens": 1},
    )
    assert r.status_code == 503


# ────────────────── DB-gated: dedup via turn_uuid ──────────────────
#
# Requires ATC_TEST_DB=1 plus the PG* vars. Inserts a synthetic agents
# row, POSTs the same turn_uuid twice through a live handler, and
# asserts one row in agent_usage and one counter increment.

import uuid
import pytest
import asyncpg


@pytest.fixture
async def live_app_and_identity():
    if os.environ.get("ATC_TEST_DB") != "1":
        pytest.skip("set ATC_TEST_DB=1 to run DB-backed tests")

    # Tokens file with one bearer that maps to the test identity.
    test_identity = f"director:workflow:test-usage-{uuid.uuid4().hex[:8]}:01"
    app = _build_app_with_tokens({
        "t-usage-director": {
            "identity": test_identity,
            "role": "director",
            "parent": None,
        },
    })

    # The handler needs a real pool; attach one by hand since we skip
    # lifespan (lifespan would also re-load tokens.json, which is fine).
    from atc.server import state
    pool = await asyncpg.create_pool(
        host=os.environ.get("PGHOST", "127.0.0.1"),
        port=int(os.environ.get("PGPORT", "5433")),
        user=os.environ.get("PGUSER", "atc"),
        password=os.environ.get("PGPASSWORD"),
        database=os.environ.get("PGDATABASE", "atc"),
        min_size=1,
        max_size=2,
    )
    state.pool = pool

    # Seed the agents row that /agent_usage will UPDATE.
    async with pool.acquire() as conn:
        await conn.execute(
            """
            INSERT INTO agents (identity, role, status, host, arch)
            VALUES ($1, 'director', 'active', 'test-host', 'x86_64')
            ON CONFLICT (identity) DO NOTHING;
            """,
            test_identity,
        )

    try:
        yield app, test_identity, pool
    finally:
        async with pool.acquire() as conn:
            await conn.execute("DELETE FROM agent_usage WHERE identity = $1;", test_identity)
            await conn.execute("DELETE FROM agents      WHERE identity = $1;", test_identity)
        await pool.close()
        state.pool = None


async def test_agent_usage_dedupes_on_turn_uuid(live_app_and_identity):
    app, identity, pool = live_app_and_identity
    turn = f"session-x:{uuid.uuid4().hex}"
    body = {
        "turn_uuid": turn,
        "session_id": "session-x",
        "input_tokens":                100,
        "output_tokens":               200,
        "cache_read_input_tokens":     50,
        "cache_creation_input_tokens": 10,
    }

    client = TestClient(app)
    r1 = client.post(
        "/agent_usage",
        headers={"Authorization": "Bearer t-usage-director"},
        json=body,
    )
    r2 = client.post(
        "/agent_usage",
        headers={"Authorization": "Bearer t-usage-director"},
        json=body,
    )
    assert r1.status_code == 204
    assert r2.status_code == 204  # dedup is silent — caller can't tell

    async with pool.acquire() as conn:
        rows = await conn.fetchval(
            "SELECT COUNT(*) FROM agent_usage WHERE identity = $1;", identity,
        )
        totals = await conn.fetchrow(
            """
            SELECT tokens_in_total, tokens_out_total, turns_total
              FROM agents WHERE identity = $1;
            """,
            identity,
        )

    assert rows == 1, "turn_uuid unique constraint should reject the second insert"
    assert totals["tokens_in_total"]  == 100
    assert totals["tokens_out_total"] == 200
    assert totals["turns_total"]      == 1
