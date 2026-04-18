"""Smoke tests for the plain-HTTP `POST /agent_usage` endpoint.

The full DB-backed behavior (dedup via `turn_uuid`, counter updates
on `agents`) is exercised by the integration tier; this module pins
the three things the Stop hook relies on:

1. `/agent_usage` is mounted at POST.
2. Missing `Authorization` → 401 (fail-closed — the hook's token can
   disappear if rotated out from under it, and we want the POST to
   error visibly rather than silently succeed).
3. `pool=None` (daemon still starting) → 503, not a 500 crash that
   would bubble as a scary error in the agent's transcript.

No ATC_TEST_DB required — we build the Starlette app in-process and
hit it via Starlette's TestClient without a `with` block (so lifespan
doesn't try to open a real Postgres pool).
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
