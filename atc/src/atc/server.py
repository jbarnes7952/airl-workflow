"""ATC MCP server — FastMCP over SSE with bearer-token auth.

Phase 1: a single `health_check` tool that hits Postgres and returns
server status. Every authenticated session can call it. More tools
(agent lifecycle, queue, approvals, etc.) are added in later phases.
"""

from __future__ import annotations

import asyncio
import logging
import os
from contextlib import asynccontextmanager
from typing import Any, AsyncIterator

import json as _json

import asyncpg
import uvicorn
from mcp.server.fastmcp import FastMCP
from starlette.applications import Starlette
from starlette.requests import Request
from starlette.responses import JSONResponse, Response
from starlette.routing import Mount, Route
from starlette.types import ASGIApp

from atc.auth import (
    InvalidTokenError,
    TokenRecord,
    extract_bearer,
    load_tokens,
    verify_token_async,
)
from atc.context import caller_var
from atc.db import create_pool
from atc.tools import agents as tools_agents
from atc.tools import approvals as tools_approvals
from atc.tools import aux as tools_aux
from atc.tools import deploy as tools_deploy
from atc.tools import forge as tools_forge
from atc.tools import overseer as tools_overseer
from atc.tools import queue as tools_queue
from atc.tools import signals as tools_signals
from atc.tools import tokens as tools_tokens

log = logging.getLogger("atc")


class AppState:
    """Singleton holder for process-wide resources."""

    pool: asyncpg.Pool | None = None
    tokens: dict[str, TokenRecord] = {}


state = AppState()


class BearerAuthMiddleware:
    """Pure ASGI middleware — verify Bearer token without buffering responses.

    BaseHTTPMiddleware wraps send() in a body-buffering shim that is
    incompatible with SSE: when the long-lived SSE connection closes,
    Starlette's shim asserts on the already-sent http.response.start message.
    Pure ASGI middleware passes send/receive through unmodified, so SSE works.

    Paths in `bypass_paths` skip auth (e.g. `/health` for Docker probes).
    The resolved TokenRecord is published to `caller_var` so tool handlers
    can authorize without threading the HTTP request through their call chain.
    """

    def __init__(
        self,
        app,
        *,
        tokens: dict[str, TokenRecord],
        bypass_paths: set[str],
        state: AppState,
    ):
        self.app = app
        self._tokens = tokens
        self._bypass = bypass_paths
        self._state = state

    async def __call__(self, scope, receive, send):
        if scope["type"] not in ("http", "websocket"):
            await self.app(scope, receive, send)
            return

        path = scope.get("path", "")
        if path in self._bypass:
            await self.app(scope, receive, send)
            return

        headers = dict(scope.get("headers", []))
        auth_bytes = headers.get(b"authorization") or headers.get(b"Authorization")
        auth_header = auth_bytes.decode() if auth_bytes else None

        try:
            bearer = extract_bearer(auth_header)
            caller = await verify_token_async(bearer, self._tokens, self._state.pool)
        except InvalidTokenError as exc:
            client = scope.get("client")
            remote = client[0] if client else "?"
            log.info("auth rejected from %s %s: %s", remote, path, exc)
            body = _json.dumps({"error": str(exc)}).encode()
            await send({
                "type": "http.response.start",
                "status": 401,
                "headers": [
                    (b"content-type", b"application/json"),
                    (b"content-length", str(len(body)).encode()),
                ],
            })
            await send({"type": "http.response.body", "body": body})
            return

        token = caller_var.set(caller)
        try:
            await self.app(scope, receive, send)
        finally:
            caller_var.reset(token)


class ErrorSignalMiddleware:
    """Pure ASGI middleware — catch unhandled exceptions and log them.

    Unhandled exceptions are caught, logged with full context (path, exception
    type, message), and then re-raised. This prevents silent failures and
    provides observability for debugging.
    """

    def __init__(self, app: ASGIApp) -> None:
        self.app = app

    async def __call__(self, scope, receive, send) -> None:
        if scope["type"] not in ("http", "websocket"):
            await self.app(scope, receive, send)
            return
        try:
            await self.app(scope, receive, send)
        except Exception as exc:
            path = scope.get("path", "unknown")
            log.error(
                "Unhandled exception on %s: %s: %s",
                path,
                type(exc).__name__,
                str(exc)[:200],
                exc_info=True,
            )
            raise


# ─────────────────────────── MCP tools ───────────────────────────
#
# FastMCP auto-enables DNS-rebinding protection (Host-header whitelist
# limited to localhost) when its `host` parameter is 127.0.0.1 / localhost
# / ::1. Passing "0.0.0.0" bypasses that auto-enable; security on the
# wire is handled by our BearerAuthMiddleware instead. DNS rebinding is
# a browser-specific attack vector that doesn't apply to Claude Code's
# MCP client.

mcp = FastMCP("atc", host="0.0.0.0")


@mcp.tool()
async def health_check() -> dict[str, Any]:
    """Report ATC daemon + Postgres status.

    Returns the Postgres server version string, the number of bearer
    tokens currently loaded, and a static 'db: ok' marker.
    """
    if state.pool is None:
        return {"db": "unavailable", "pg_version": None, "tokens_loaded": len(state.tokens)}
    async with state.pool.acquire() as conn:
        version = await conn.fetchval("SELECT version();")
    return {
        "db": "ok",
        "pg_version": version,
        "tokens_loaded": len(state.tokens),
    }


# Phase 2 tools: agent lifecycle + tree observability.
tools_agents.register_tools(mcp, state)

# Phase 3 tools: Overseer coordination + escalation inbox + broadcasts.
tools_overseer.register_tools(mcp, state)

# Phase 4 tools: issue queue, dispatch routing, worktree lifecycle, sequences, repo config.
tools_queue.register_tools(mcp, state)

# Phase 5 tools: signal_event / wait_for_event / ack_event / query_events.
tools_signals.register_tools(mcp, state)

# Phase 6 tools: approval chain — submit, critic_review, approve, request_fix,
# escalate, merge_approved, record_merge_failure, revert, cascade, unblock.
tools_approvals.register_tools(mcp, state)

# Phase 7 tools: forge-abstracted issue/comment/MR operations (Gitea, GitHub).
tools_forge.register_tools(mcp, state)

# Phase 9 tools: audit, version bumps, Slack, fixpoint, test enforcement, CI failures.
tools_aux.register_tools(mcp, state)

# Phase 10 tools: ephemeral token minting.
tools_tokens.register_tools(mcp, state)

# Deployer sidecar tools: request_deploy, query_deploys, deploy_claim,
# deploy_complete, register_deployer, unregister_deployer.
tools_deploy.register_tools(mcp, state)


# ─────────────────── Liveness endpoint (no auth) ───────────────────


async def http_health(_: Request) -> Response:
    """Plain HTTP `/health` for Docker healthchecks — bypasses bearer auth."""
    if state.pool is None:
        return JSONResponse({"status": "starting"}, status_code=503)
    try:
        async with state.pool.acquire() as conn:
            await conn.fetchval("SELECT 1;")
        return JSONResponse({"status": "ok"})
    except Exception as exc:
        return JSONResponse({"status": "error", "detail": str(exc)}, status_code=503)


# ─────────────────── Usage reporting endpoint ─────────────────────


async def http_agent_usage(request: Request) -> Response:
    """Plain HTTP `POST /agent_usage` for Claude Code Stop hooks.

    Body JSON: {input_tokens, output_tokens, cache_read_input_tokens,
    cache_creation_input_tokens, turn_uuid, session_id?}. `turn_uuid`
    dedupes repeat firings (Claude's stop_hook_active path can re-run
    the hook; flaky networks can retry). Identity comes from the bearer
    token — callers cannot spoof it.
    """
    if state.pool is None:
        return JSONResponse({"status": "starting"}, status_code=503)

    try:
        body = await request.json()
    except Exception:
        return JSONResponse({"error": "body must be valid JSON"}, status_code=400)

    turn_uuid = body.get("turn_uuid")
    if not isinstance(turn_uuid, str) or not turn_uuid:
        return JSONResponse({"error": "turn_uuid required"}, status_code=400)

    def _int(field: str) -> int:
        v = body.get(field, 0)
        return int(v) if isinstance(v, (int, float)) else 0

    in_toks = _int("input_tokens")
    out_toks = _int("output_tokens")
    cache_read = _int("cache_read_input_tokens")
    cache_create = _int("cache_creation_input_tokens")
    session_id = body.get("session_id")
    if session_id is not None and not isinstance(session_id, str):
        session_id = None

    caller: TokenRecord = caller_var.get()
    async with state.pool.acquire() as conn:
        async with conn.transaction():
            inserted = await conn.fetchval(
                """
                INSERT INTO agent_usage (
                    identity, input_tokens, output_tokens,
                    cache_read_input_tokens, cache_creation_input_tokens,
                    session_id, turn_uuid
                )
                VALUES ($1,$2,$3,$4,$5,$6,$7)
                ON CONFLICT (turn_uuid) DO NOTHING
                RETURNING id;
                """,
                caller.identity, in_toks, out_toks, cache_read, cache_create,
                session_id, turn_uuid,
            )
            if inserted is None:
                # Duplicate turn_uuid — respect idempotency, do nothing else.
                return Response(status_code=204)

            await conn.execute(
                """
                UPDATE agents
                   SET tokens_in_total  = tokens_in_total  + $2,
                       tokens_out_total = tokens_out_total + $3,
                       turns_total      = turns_total      + 1,
                       last_usage_at    = datetime_now(),
                       updated_at       = datetime_now()
                 WHERE identity = $1;
                """,
                caller.identity, in_toks, out_toks,
            )
    return Response(status_code=204)


# ───────────────────────── App builder ─────────────────────────


@asynccontextmanager
async def lifespan(app: Starlette) -> AsyncIterator[None]:
    tokens_path = os.environ.get("ATC_TOKENS_FILE", "/etc/atc/tokens.json")
    state.tokens = load_tokens(tokens_path)
    log.info("Loaded %d bearer tokens from %s", len(state.tokens), tokens_path)

    state.pool = await create_pool()
    log.info(
        "Postgres pool opened (host=%s port=%s db=%s)",
        os.environ.get("PGHOST", "127.0.0.1"),
        os.environ.get("PGPORT", "5433"),
        os.environ.get("PGDATABASE", "atc"),
    )

    # Phase 2 background task: heartbeat-timeout marker.
    hb_task = asyncio.create_task(
        tools_agents.heartbeat_monitor(
            state,
            interval_sec=int(os.environ.get("ATC_HEARTBEAT_INTERVAL", "30")),
            timeout_sec=int(os.environ.get("ATC_HEARTBEAT_TIMEOUT", "90")),
        ),
        name="atc.heartbeat_monitor",
    )
    gc_task = asyncio.create_task(
        tools_agents.gc_agents(
            state,
            interval_sec=int(os.environ.get("ATC_GC_INTERVAL", "3600")),
            ttl_sec=int(os.environ.get("ATC_GC_TTL", "86400")),
            silent_ttl_sec=int(os.environ.get("ATC_GC_SILENT_TTL", "14400")),
        ),
        name="atc.gc_agents",
    )

    try:
        yield
    finally:
        hb_task.cancel()
        try:
            await hb_task
        except (asyncio.CancelledError, Exception):  # noqa: BLE001
            pass
        gc_task.cancel()
        try:
            await gc_task
        except (asyncio.CancelledError, Exception):  # noqa: BLE001
            pass
        if state.pool is not None:
            await state.pool.close()
            log.info("Postgres pool closed")


def build_app() -> Starlette:
    """Construct the Starlette ASGI app ATC listens on."""
    # Preload tokens so the auth middleware has them at the time of routing.
    # They get re-loaded in lifespan too — the extra work is trivial and
    # keeps the middleware from having to reach into `state` at request time.
    tokens_path = os.environ.get("ATC_TOKENS_FILE", "/etc/atc/tokens.json")
    state.tokens = load_tokens(tokens_path)

    # FastMCP exposes its SSE transport as a Starlette sub-app.
    mcp_app = mcp.sse_app()

    inner = Starlette(
        routes=[
            Route("/health", http_health, methods=["GET"]),
            Route("/agent_usage", http_agent_usage, methods=["POST"]),
            Mount("/", app=mcp_app),
        ],
        lifespan=lifespan,
    )
    # Wrap with pure ASGI auth middleware (not BaseHTTPMiddleware) so that
    # the SSE endpoint isn't broken by Starlette's response-buffering shim.
    app = BearerAuthMiddleware(
        inner,
        tokens=state.tokens,
        bypass_paths={"/health"},
        state=state,
    )
    # Wrap with error-signal middleware (outermost) so all exceptions are caught.
    app = ErrorSignalMiddleware(app)
    return app


# ───────────────────────── Entrypoint ─────────────────────────


def main() -> None:
    logging.basicConfig(
        level=os.environ.get("ATC_LOG_LEVEL", "INFO"),
        format="%(asctime)s %(levelname)s %(name)s: %(message)s",
    )
    log.info("ATC starting")

    host = os.environ.get("ATC_HOST", "0.0.0.0")
    port = int(os.environ.get("ATC_PORT", "8765"))

    app = build_app()

    uvicorn.run(
        app,
        host=host,
        port=port,
        log_level=os.environ.get("ATC_LOG_LEVEL", "info").lower(),
        access_log=True,
    )


if __name__ == "__main__":
    main()
