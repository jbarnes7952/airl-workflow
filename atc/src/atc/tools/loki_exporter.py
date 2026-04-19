"""Background task: poll agent_events and push to Loki.

Best-effort — silently skips if Loki is unreachable. Runs as an asyncio
task alongside the ATC server's heartbeat monitor.
"""

from __future__ import annotations

import asyncio
import json
import logging
import os
import time
from typing import Any

import asyncpg
import httpx

log = logging.getLogger(__name__)

LOKI_URL = os.environ.get("LOKI_PUSH_URL", "http://127.0.0.1:3100/loki/api/v1/push")
POLL_INTERVAL = int(os.environ.get("LOKI_POLL_INTERVAL", "10"))


def _to_ns(dt: Any) -> str:
    """Convert a datetime or string to Loki nanosecond timestamp string."""
    if hasattr(dt, "timestamp"):
        return str(int(dt.timestamp() * 1e9))
    return str(int(time.time() * 1e9))


async def push_events(pool: asyncpg.Pool, last_id: int) -> int:
    """Fetch new agent_events rows and push to Loki. Returns last processed id."""
    async with pool.acquire() as conn:
        rows = await conn.fetch(
            "SELECT id, actor, action, target, detail, logged_at "
            "FROM audit_log WHERE id > $1 ORDER BY id LIMIT 200",
            last_id,
        )
    if not rows:
        return last_id

    streams = []
    for row in rows:
        labels = {
            "job": "atc_events",
            "action": str(row["action"] or ""),
            "actor": str(row["actor"] or "").split(":")[0],  # role prefix only
        }
        line = json.dumps({
            "actor": row["actor"],
            "action": row["action"],
            "target": row["target"],
            "detail": row["detail"],
        })
        streams.append({
            "stream": labels,
            "values": [[_to_ns(row["logged_at"]), line]],
        })

    payload = {"streams": streams}
    try:
        async with httpx.AsyncClient(timeout=5.0) as client:
            resp = await client.post(LOKI_URL, json=payload)
            if resp.status_code not in (200, 204):
                log.debug("loki push returned %d", resp.status_code)
    except Exception as exc:
        log.debug("loki push failed (best-effort): %s", exc)

    return rows[-1]["id"]


async def loki_exporter(pool: asyncpg.Pool) -> None:
    """Long-running task: export audit_log rows to Loki every POLL_INTERVAL seconds."""
    last_id = 0
    # Seed last_id to current max so we only export future events.
    try:
        async with pool.acquire() as conn:
            last_id = (await conn.fetchval("SELECT COALESCE(MAX(id), 0) FROM audit_log")) or 0
    except Exception:
        pass

    log.info("loki_exporter starting (url=%s interval=%ds)", LOKI_URL, POLL_INTERVAL)
    while True:
        await asyncio.sleep(POLL_INTERVAL)
        try:
            last_id = await push_events(pool, last_id)
        except Exception as exc:
            log.debug("loki_exporter error (continuing): %s", exc)
