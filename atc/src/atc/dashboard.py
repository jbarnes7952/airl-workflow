"""ATC web dashboard — Postgres-backed port of v1's web/server.py.

Serves:
  GET  /                 → static index.html
  GET  /api/data         → aggregated workflow state as JSON
  GET  /api/repos        → per-repo metadata (Phase 1: returns stubs)
  POST /api/triage       → (Phase 1: 501) in v1 this shelled out to
                            scripts/gh-triage.sh; v2 will route through
                            an ATC MCP tool
  POST /api/gh-approve   → (Phase 1: 501) same story

The dashboard reads Postgres directly (same credentials as ATC via the
shared atc.env). No auth — LAN-internal, read-only. Deployed as a
separate container `atc-dashboard` listening on port 7654 (matching v1
so existing bookmarks work).
"""

from __future__ import annotations

import logging
import os
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Any, AsyncIterator

import asyncpg
import httpx
import uvicorn
from starlette.applications import Starlette
from starlette.requests import Request
from starlette.responses import JSONResponse
from starlette.routing import Mount, Route
from starlette.staticfiles import StaticFiles

from atc.db import create_pool

log = logging.getLogger("atc.dashboard")

# Display order for repos on the dashboard. Matches v1 web/server.py.
ECOSYSTEM_REPOS = [
    "AIRL", "CairLI", "airline", "AIRL_castle", "airl_kafka_cli",
    "AirTraffic", "AirLog", "AIReqL", "airtools", "AIRLchart",
    "AIRL_bench", "kafka_sdk_bench", "AIRLOS", "canopy", "AirMux",
    "AirPalace", "AirVault", "AirSQL",
]

STATIC_ROOT = Path(os.environ.get("ATC_DASHBOARD_STATIC", "/app/web"))


class AppState:
    pool: asyncpg.Pool | None = None
    gitea_commit_cache: dict = {}   # repo name → last-known-good commit dict
    gitea_full_cache: list = []     # last full repos response
    gitea_cache_at: float = 0.0     # epoch seconds of last successful full fetch


state = AppState()


# ─────────────────── Postgres query helpers ───────────────────


async def _scalar(conn, sql: str, *args) -> Any:
    row = await conn.fetchrow(sql, *args)
    return row[0] if row else 0


async def _rows(conn, sql: str, *args) -> list[dict]:
    records = await conn.fetch(sql, *args)
    return [dict(r) for r in records]


async def query_all(pool: asyncpg.Pool, user_filter: str = "") -> dict:
    """Port of v1 web/server.py::query_all, adapted to Postgres.

    `user_filter` filters tables with user_id / creator_id columns. Empty
    string = no filter (global view). Shape matches v1's JSON exactly so
    index.html consumes it unchanged.
    """
    async with pool.acquire() as conn:
        stats = {
            "issues_queued":      await _scalar(conn, "SELECT COUNT(*) FROM issue_queue WHERE status='queued'"),
            "issues_assigned":    await _scalar(conn, "SELECT COUNT(*) FROM issue_queue WHERE status='assigned'"),
            "issues_completed":   await _scalar(conn, "SELECT COUNT(*) FROM issue_queue WHERE status='completed'"),
            "issues_cancelled":   await _scalar(conn, "SELECT COUNT(*) FROM issue_queue WHERE status='cancelled'"),
            "active_workers":     await _scalar(conn, "SELECT COUNT(*) FROM agents WHERE status='active' AND role <> 'director'"),
            "blocked_workers":    await _scalar(conn, "SELECT COUNT(*) FROM agents WHERE status='blocked' AND role <> 'director'"),
            "pending_merges":     await _scalar(conn, "SELECT COUNT(*) FROM approval_specs WHERE merge_status='pending'"),
            "open_escalations":   await _scalar(conn, "SELECT COUNT(*) FROM escalations WHERE resolution_status='open'"),
            "total_issues":       await _scalar(conn, "SELECT COUNT(*) FROM issue_queue"),
            "total_worktrees":    await _scalar(conn, "SELECT COUNT(*) FROM worktrees"),
            "gh_pending_triage":  await _scalar(conn, "SELECT COUNT(*) FROM gh_issues WHERE workflow_stage='pending_triage'"),
            "gh_awaiting_review": await _scalar(conn, "SELECT COUNT(*) FROM gh_issues WHERE workflow_stage IN ('plan_review','spec_review')"),
        }

        iq_filter = "AND creator_id = $1" if user_filter else ""
        uf_filter = "AND user_id    = $1" if user_filter else ""
        args = (user_filter,) if user_filter else ()

        issues = await _rows(conn, f"""
            SELECT id, project, issue_ref, creator_id AS user_id, title, priority, status,
                   assigned_to, worker_user_id, created_at, updated_at
              FROM issue_queue
             WHERE TRUE {iq_filter}
             ORDER BY
                 CASE status WHEN 'assigned' THEN 0 WHEN 'queued' THEN 1 ELSE 2 END,
                 priority ASC,
                 updated_at DESC
        """, *args)

        worktrees = await _rows(conn, f"""
            SELECT name, user_id, repo, issue_ref, worker_id, status, created_at, updated_at
              FROM worktrees
             WHERE TRUE {uf_filter}
             ORDER BY
                 CASE status WHEN 'active' THEN 0 WHEN 'submitted' THEN 1
                             WHEN 'merged' THEN 2 ELSE 3 END,
                 updated_at DESC
        """, *args)

        approvals = await _rows(conn, f"""
            SELECT spec_id, project, user_id, worker_id, issue_ref, summary, test_results,
                   g3_verified, critic_status, merge_status, artifact_path, created_at
              FROM approval_specs
             WHERE TRUE {uf_filter}
             ORDER BY created_at DESC
        """, *args)

        escalations = await _rows(conn, """
            SELECT report_id, submission_type, worker_id, issue_ref, reason,
                   critic_category, recommended_action, resolution_status,
                   artifact_path, created_at, resolved_at
              FROM escalations
             ORDER BY
                 CASE resolution_status WHEN 'open' THEN 0 ELSE 1 END,
                 created_at DESC
        """)

        versions = await _rows(conn, """
            SELECT project, major, minor, patch, updated_by, updated_at
              FROM project_versions
             ORDER BY project ASC
        """)

        version_history = await _rows(conn, """
            SELECT project, from_version, to_version, bump_type,
                   approval_spec, issue_ref, bumped_at
              FROM version_history
             ORDER BY bumped_at DESC
             LIMIT 50
        """)

        agents = await _rows(conn, f"""
            SELECT identity, user_id, role, project, status, parent_identity,
                   created_at, updated_at,
                   tokens_in_total, tokens_out_total, turns_total, last_usage_at
              FROM agents
             WHERE TRUE {uf_filter}
             ORDER BY
                 CASE status WHEN 'active' THEN 0 WHEN 'blocked' THEN 1 ELSE 2 END,
                 CASE role WHEN 'director' THEN 0 WHEN 'supervisor' THEN 1 ELSE 2 END,
                 identity
        """, *args)

        audit = await _rows(conn, """
            SELECT id, actor, action, target, detail, logged_at
              FROM audit_log
             ORDER BY logged_at DESC
             LIMIT 100
        """)

        req_specs = await _rows(conn, """
            SELECT spec_id, requesting_agent, source_repo, target_repo,
                   reason, proposed_change, priority, status,
                   artifact_path, created_at, updated_at
              FROM req_specs
             ORDER BY
                 CASE status WHEN 'pending_review' THEN 0 WHEN 'approved' THEN 1
                             WHEN 'dispatched' THEN 2 ELSE 3 END,
                 created_at DESC
        """)

        gh_issues = await _rows(conn, """
            SELECT id, gh_issue_number, gh_repo, gh_url, title, workflow_stage,
                   project, priority, issue_ref, created_at, updated_at
              FROM gh_issues
             ORDER BY
                 CASE workflow_stage
                     WHEN 'pending_triage' THEN 0 WHEN 'plan_review'  THEN 1
                     WHEN 'spec_review'    THEN 2 WHEN 'plan_pending' THEN 3
                     WHEN 'spec_pending'   THEN 4 WHEN 'dispatched'   THEN 5
                     WHEN 'in_progress'    THEN 6 ELSE 7
                 END,
                 created_at DESC
        """)

        deploys = await _rows(conn, """
            SELECT id, targets, reason, status, requested_by,
                   claimed_by, claimed_at, completed_at, exit_code,
                   created_at
              FROM deploy_requests
             ORDER BY id DESC
             LIMIT 10
        """)

        user_rows = await _rows(conn, """
            SELECT DISTINCT user_id FROM (
                SELECT creator_id AS user_id FROM issue_queue WHERE creator_id IS NOT NULL
                UNION SELECT user_id FROM worktrees WHERE user_id IS NOT NULL
                UNION SELECT user_id FROM agents    WHERE user_id IS NOT NULL
            ) u
             ORDER BY user_id
        """)
        user_ids = [r["user_id"] for r in user_rows]

    return {
        "stats":           stats,
        "users":           user_ids,
        "issues":          issues,
        "worktrees":       worktrees,
        "approvals":       approvals,
        "escalations":     escalations,
        "versions":        versions,
        "version_history": version_history,
        "agents":          agents,
        "audit":           audit,
        "req_specs":       req_specs,
        "gh_issues":       gh_issues,
        "deploys":         deploys,
        "current_user":    None,
    }


# ─────────────────────────── Routes ───────────────────────────


async def api_data(request: Request) -> JSONResponse:
    if state.pool is None:
        return JSONResponse({"error": "pool unavailable"}, status_code=503)
    user_filter = request.query_params.get("user", "")
    try:
        data = await query_all(state.pool, user_filter=user_filter)
        data["current_user"] = os.environ.get("AIRL_USER") or ""
        return JSONResponse(data)
    except Exception as exc:
        log.exception("api_data failed")
        return JSONResponse({"error": str(exc)}, status_code=500)


async def api_repos(_: Request) -> JSONResponse:
    """Per-repo metadata. Phase 1 stub: returns empty `exists=False` entries.
    Phase 7 will populate this by querying the Gitea API for last commit +
    CI status on each repo.
    """
    return JSONResponse([
        {"name": r, "exists": False, "note": "pending Gitea API integration"}
        for r in ECOSYSTEM_REPOS
    ])


async def api_gitea_repos(_: Request) -> JSONResponse:
    """Proxy Gitea org repos with commit data.

    Full result is cached for 60 s. On a per-repo branch-fetch failure the
    last-known-good commit is returned so transient Gitea hiccups don't blank
    rows. Requests are serialised (no parallelism) to avoid overwhelming the
    NAS-hosted Gitea instance.
    """
    import asyncio as _asyncio
    import time as _time

    # Serve from full cache if fresh (< 60 s old) and non-empty
    if state.gitea_full_cache and (_time.monotonic() - state.gitea_cache_at) < 60:
        return JSONResponse(state.gitea_full_cache)

    base  = os.environ.get("GITEA_URL", "http://127.0.0.1:8418")
    org   = os.environ.get("GITEA_ORG", "MinimumBuilds")
    token = os.environ.get("GITEA_TOKEN", "")
    headers = {"Authorization": f"token {token}"} if token else {}

    try:
        async with httpx.AsyncClient(
            timeout=httpx.Timeout(connect=5.0, read=10.0, write=5.0, pool=5.0),
            limits=httpx.Limits(max_connections=4, max_keepalive_connections=2),
        ) as client:
            resp = await client.get(
                f"{base}/api/v1/orgs/{org}/repos",
                params={"limit": 50, "page": 1},
                headers=headers,
            )
            resp.raise_for_status()
            raw = resp.json() if isinstance(resp.json(), list) else []

            import asyncio as _asyncio
            import urllib.request as _urlreq
            import json as _json

            def _fetch_commit_sync(name: str, branch: str) -> dict:
                """Synchronous urllib fetch — reliable on NAS Gitea, run via to_thread."""
                url = f"{base}/api/v1/repos/{org}/{name}/branches/{branch}"
                req = _urlreq.Request(url, headers=headers)
                try:
                    with _urlreq.urlopen(req, timeout=12) as resp:
                        data = _json.loads(resp.read())
                    c = data.get("commit", {})
                    result = {
                        "hash":    c.get("id", "")[:7],
                        "subject": c.get("message", "").split("\n")[0][:80],
                        "iso":     c.get("timestamp"),
                    }
                    state.gitea_commit_cache[name] = result
                    return result
                except Exception:
                    pass
                return state.gitea_commit_cache.get(
                    name, {"hash": "", "subject": "", "iso": None}
                )

            # Run sync urllib fetches in thread executor — avoids httpx connection
            # pool issues with NAS-hosted Gitea; urllib opens a fresh socket each time.
            commits = []
            for r in raw:
                name   = r.get("name", "")
                branch = r.get("default_branch", "main")
                result = await _asyncio.to_thread(_fetch_commit_sync, name, branch)
                commits.append(result)

    except Exception as exc:
        log.warning("Gitea repos fetch failed: %s", exc)
        return JSONResponse(state.gitea_full_cache or [])

    repos = []
    for r, commit in zip(raw, commits):
        repos.append({
            "name":     r.get("name", ""),
            "exists":   True,
            "version":  None,
            "commit":   commit,
            "ci":       None,
            "html_url": r.get("html_url", ""),
        })
    repos.sort(key=lambda x: x["name"].lower())

    state.gitea_full_cache = repos
    state.gitea_cache_at   = _time.monotonic()
    return JSONResponse(repos)


async def api_triage(_: Request) -> JSONResponse:
    return JSONResponse(
        {"error": "Not yet implemented in v2. Will be routed through an ATC MCP tool."},
        status_code=501,
    )


async def api_gh_approve(_: Request) -> JSONResponse:
    return JSONResponse(
        {"error": "Not yet implemented in v2. Will be routed through an ATC MCP tool."},
        status_code=501,
    )


# ─────────────────────────── App builder ───────────────────────────


@asynccontextmanager
async def lifespan(app: Starlette) -> AsyncIterator[None]:
    state.pool = await create_pool()
    log.info(
        "Dashboard Postgres pool opened (host=%s port=%s db=%s)",
        os.environ.get("PGHOST", "127.0.0.1"),
        os.environ.get("PGPORT", "5433"),
        os.environ.get("PGDATABASE", "atc"),
    )
    try:
        yield
    finally:
        if state.pool is not None:
            await state.pool.close()
            log.info("Dashboard Postgres pool closed")


def build_app() -> Starlette:
    if not STATIC_ROOT.exists():
        log.warning("Dashboard static root not found: %s", STATIC_ROOT)
    return Starlette(
        routes=[
            Route("/api/data",         api_data,         methods=["GET"]),
            Route("/api/repos",        api_repos,        methods=["GET"]),
            Route("/api/gitea-repos",  api_gitea_repos,  methods=["GET"]),
            Route("/api/triage",       api_triage,       methods=["POST"]),
            Route("/api/gh-approve", api_gh_approve, methods=["POST"]),
            # Static files last — serves index.html and any other assets.
            Mount("/", app=StaticFiles(directory=str(STATIC_ROOT), html=True)),
        ],
        lifespan=lifespan,
    )


# ─────────────────────────── Entrypoint ───────────────────────────


def main() -> None:
    logging.basicConfig(
        level=os.environ.get("ATC_LOG_LEVEL", "INFO"),
        format="%(asctime)s %(levelname)s %(name)s: %(message)s",
    )
    log.info("ATC dashboard starting")

    host = os.environ.get("ATC_DASHBOARD_HOST", "0.0.0.0")
    port = int(os.environ.get("ATC_DASHBOARD_PORT", "7654"))

    uvicorn.run(
        build_app(),
        host=host,
        port=port,
        log_level=os.environ.get("ATC_LOG_LEVEL", "info").lower(),
        access_log=True,
    )


if __name__ == "__main__":
    main()
