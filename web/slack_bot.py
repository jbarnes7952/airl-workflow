#!/usr/bin/env python3
"""
slack_bot.py — AIRL Workflow Slack integration.

Architecture:
  workflow scripts  →  slack-notify.sh  →  POST localhost:7655/notify  →  this bot  →  Slack
  Slack (buttons / slash cmds)  →  Socket Mode  →  this bot  →  subprocess → workflow scripts

All subprocess calls use list args (never shell=True) to prevent injection.

Required env:
  SLACK_BOT_TOKEN   xoxb-... (bot OAuth token)
  SLACK_APP_TOKEN   xapp-... (app-level token for Socket Mode)

Optional env:
  AIRL_SLACK_CHANNEL             default: #airl-workflow
  AIRL_SLACK_ESCALATION_CHANNEL  default: #airl-escalations
  SLACK_NOTIFY_PORT              default: 7655
  AIRL_WORKFLOW_DIR              default: parent of this file's directory
"""

import json
import logging
import os
import sqlite3
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

from slack_bolt import App
from slack_bolt.adapter.socket_mode import SocketModeHandler

# ── Liveness state ────────────────────────────────────────────────────────────
# HEARTBEAT_TS is bumped by a background thread that verifies Socket Mode is
# connected. /healthz rejects the bot as unhealthy if the last beat is older
# than HEARTBEAT_STALE_SEC (set to 3x the beat interval to tolerate a miss).
HEARTBEAT_INTERVAL_SEC = 15
HEARTBEAT_STALE_SEC = 45
_heartbeat_ts = 0.0
_heartbeat_lock = threading.Lock()
_socket_handler: "SocketModeHandler | None" = None

# ── Config ────────────────────────────────────────────────────────────────────

WORKFLOW_DIR = Path(os.environ.get("AIRL_WORKFLOW_DIR", Path(__file__).parent.parent))
DB_PATH = WORKFLOW_DIR / "db" / "workflow.db"
SCRIPTS_DIR = WORKFLOW_DIR / "scripts"

CHANNEL = os.environ.get("AIRL_SLACK_CHANNEL", "#airl-workflow")
ESC_CHANNEL = os.environ.get("AIRL_SLACK_ESCALATION_CHANNEL", "#airl-escalations")
PORT = int(os.environ.get("SLACK_NOTIFY_PORT", "7655"))

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
log = logging.getLogger("airl-slack-bot")

# ── Bolt app ──────────────────────────────────────────────────────────────────

app = App(token=os.environ["SLACK_BOT_TOKEN"])

# ── DB helpers ────────────────────────────────────────────────────────────────

def db_connect():
    conn = sqlite3.connect(str(DB_PATH), timeout=5)
    conn.row_factory = sqlite3.Row
    return conn


def dedup_and_record(event_type: str, entity_id: str, channel: str) -> bool:
    """Return True if this notification should be sent. Records it.

    dispatch events always fire — an issue can be re-dispatched after
    cancellation or failure, and the operator needs to see it each time.
    All other events (merge, version_bump, etc.) are deduped by (event_type, entity_id).
    """
    try:
        with db_connect() as conn:
            if event_type == "dispatch":
                # Always notify on dispatch — delete existing row first so re-dispatches fire
                conn.execute(
                    "DELETE FROM slack_notifications WHERE event_type=? AND entity_id=?",
                    (event_type, entity_id),
                )
                conn.execute(
                    "INSERT INTO slack_notifications (event_type, entity_id, slack_channel) VALUES (?,?,?)",
                    (event_type, entity_id, channel),
                )
                return True
            else:
                conn.execute(
                    "INSERT OR IGNORE INTO slack_notifications (event_type, entity_id, slack_channel) VALUES (?,?,?)",
                    (event_type, entity_id, channel),
                )
                return conn.execute(
                    "SELECT changes()"
                ).fetchone()[0] > 0
    except Exception as e:
        log.warning("dedup DB error: %s", e)
        return True  # send anyway on DB error


def update_slack_ts(event_type: str, entity_id: str, ts: str):
    try:
        with db_connect() as conn:
            conn.execute(
                "UPDATE slack_notifications SET slack_ts=? WHERE event_type=? AND entity_id=?",
                (ts, event_type, entity_id),
            )
    except Exception as e:
        log.warning("update_slack_ts DB error: %s", e)


def get_slack_ts(event_type: str, entity_id: str) -> str | None:
    try:
        with db_connect() as conn:
            row = conn.execute(
                "SELECT slack_ts FROM slack_notifications WHERE event_type=? AND entity_id=?",
                (event_type, entity_id),
            ).fetchone()
            return row["slack_ts"] if row else None
    except Exception as e:
        log.warning("get_slack_ts DB error: %s", e)
        return None

# ── Script runner ─────────────────────────────────────────────────────────────

def run_script(script_name: str, args: list[str], timeout: int = 30) -> tuple[int, str, str]:
    """Run a workflow script with list args (no shell=True). Returns (returncode, stdout, stderr)."""
    cmd = [str(SCRIPTS_DIR / script_name)] + args
    result = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)  # noqa: S603
    return result.returncode, result.stdout.strip(), result.stderr.strip()

# ── Block Kit formatters ──────────────────────────────────────────────────────

def fmt_dispatch(p: dict) -> list:
    return [
        {
            "type": "section",
            "text": {
                "type": "mrkdwn",
                "text": f":rocket: *Dispatched* `{p.get('issue_ref','?')}` → *{p.get('project','?')}*\n{p.get('title','')}",
            },
        },
        {
            "type": "context",
            "elements": [{"type": "mrkdwn", "text": f"Worker: `{p.get('worker_id','?')}` | Priority: {p.get('priority','?')}"}],
        },
    ]


def fmt_submit(p: dict) -> list:
    return [
        {
            "type": "section",
            "text": {
                "type": "mrkdwn",
                "text": f":white_check_mark: *Submitted* `{p.get('submission_id','?')}` — `{p.get('issue_ref','?')}` ({p.get('project','?')})",
            },
        },
        {
            "type": "context",
            "elements": [{"type": "mrkdwn", "text": f"Worker: `{p.get('worker_id','?')}`"}],
        },
    ]


def fmt_merge(p: dict) -> list:
    return [
        {
            "type": "section",
            "text": {
                "type": "mrkdwn",
                "text": f":merged: *Merged* `{p.get('issue_ref','?')}` into *{p.get('project','?')}* main",
            },
        },
        {
            "type": "context",
            "elements": [{"type": "mrkdwn", "text": f"Spec: `{p.get('spec_id','?')}` | Worker: `{p.get('worker_id','?')}`"}],
        },
    ]


def fmt_version_bump(p: dict) -> list:
    return [
        {
            "type": "section",
            "text": {
                "type": "mrkdwn",
                "text": f":label: *Release* *{p.get('project','?')}* `{p.get('from_version','?')}` → `{p.get('to_version','?')}` ({p.get('bump_type','?')})",
            },
        },
        {
            "type": "context",
            "elements": [{"type": "mrkdwn", "text": f"Issue: `{p.get('issue_ref','?')}`"}],
        },
    ]


def fmt_critic_block(p: dict) -> list:
    return [
        {
            "type": "section",
            "text": {
                "type": "mrkdwn",
                "text": f":x: *Critic BLOCKED* `{p.get('submission_id','?')}` — review required before merge.",
            },
        },
    ]


def fmt_ci_failure(p: dict) -> list:
    return [
        {
            "type": "section",
            "text": {
                "type": "mrkdwn",
                "text": (
                    f":rotating_light: *CI Failure* `{p.get('project','?')}` — "
                    f"`{p.get('workflow','?')}` @ `{p.get('sha','?')}`\n"
                    f"Issue: `{p.get('issue_ref','?')}`"
                ),
            },
        },
    ]


def fmt_req_spec_block(p: dict) -> list:
    return [
        {
            "type": "section",
            "text": {
                "type": "mrkdwn",
                "text": (
                    f":construction: *Req Spec* `{p.get('spec_id','?')}` — "
                    f"worker `{p.get('worker_id','?')}` blocked on `{p.get('target_repo','?')}`"
                    f" ({p.get('priority','?')} priority)"
                ),
            },
        },
    ]


def fmt_escalation(p: dict) -> list:
    report_id = p.get("report_id", "?")
    return [
        {
            "type": "section",
            "text": {
                "type": "mrkdwn",
                "text": (
                    f":warning: *Escalation* `{report_id}`\n"
                    f"Issue: `{p.get('issue_ref','?')}` | Worker: `{p.get('worker_id','?')}`\n"
                    f"Category: `{p.get('critic_category','?')}` | Recommended: _{p.get('recommended_action','?')}_\n"
                    f">_{p.get('reason','')}_"
                ),
            },
        },
        {
            "type": "actions",
            "elements": [
                {
                    "type": "button",
                    "text": {"type": "plain_text", "text": "Re-scope"},
                    "style": "primary",
                    "action_id": "escalation_decision",
                    "value": f"{report_id}:re_scope",
                },
                {
                    "type": "button",
                    "text": {"type": "plain_text", "text": "Re-assign"},
                    "action_id": "escalation_decision",
                    "value": f"{report_id}:re_assign",
                },
                {
                    "type": "button",
                    "text": {"type": "plain_text", "text": "Cancel"},
                    "style": "danger",
                    "action_id": "escalation_decision",
                    "value": f"{report_id}:cancel",
                    "confirm": {
                        "title": {"type": "plain_text", "text": "Cancel this issue?"},
                        "text": {"type": "mrkdwn", "text": "This will cancel the issue and idle the worker. Are you sure?"},
                        "confirm": {"type": "plain_text", "text": "Yes, cancel"},
                        "deny": {"type": "plain_text", "text": "No"},
                    },
                },
            ],
        },
    ]

# ── Event dispatcher ──────────────────────────────────────────────────────────

def handle_notify(event_type: str, payload: dict):
    """Route an incoming notification event to the right Block Kit formatter and channel."""
    formatters = {
        "dispatch":     (fmt_dispatch,     CHANNEL,     "issue_ref"),
        "submit":       (fmt_submit,       CHANNEL,     "submission_id"),
        "merge":        (fmt_merge,        CHANNEL,     "issue_ref"),
        "version_bump": (fmt_version_bump, CHANNEL,     "issue_ref"),
        "critic_block": (fmt_critic_block, CHANNEL,     "submission_id"),
        "ci_failure":   (fmt_ci_failure,   CHANNEL,     "issue_ref"),
        "req_spec_block":(fmt_req_spec_block, CHANNEL,  "spec_id"),
        "escalation":   (fmt_escalation,   ESC_CHANNEL, "report_id"),
    }

    if event_type not in formatters:
        log.warning("Unknown event_type: %s", event_type)
        return

    formatter, channel, entity_key = formatters[event_type]
    entity_id = payload.get(entity_key, "unknown")

    if not dedup_and_record(event_type, entity_id, channel):
        log.info("Duplicate notification suppressed: %s/%s", event_type, entity_id)
        return

    blocks = formatter(payload)
    try:
        result = app.client.chat_postMessage(channel=channel, blocks=blocks, text=f"[{event_type}] {entity_id}")
        ts = result.get("ts")
        if ts:
            update_slack_ts(event_type, entity_id, ts)
        log.info("Posted %s/%s to %s (ts=%s)", event_type, entity_id, channel, ts)
    except Exception as e:
        log.error("Failed to post %s: %s", event_type, e)

# ── Internal HTTP listener (receives from slack-notify.sh) ───────────────────

def _healthz_report() -> tuple[int, dict]:
    """Compute liveness. 200 = healthy, 503 = unhealthy.

    Checks: Socket Mode connected, heartbeat recent, DB readable.
    """
    now = time.time()
    with _heartbeat_lock:
        last_beat = _heartbeat_ts
    age = now - last_beat if last_beat else None

    socket_connected = False
    if _socket_handler is not None:
        client = getattr(_socket_handler, "client", None)
        if client is not None:
            socket_connected = bool(getattr(client, "is_connected", lambda: False)())

    db_ok = False
    db_err = None
    try:
        with db_connect() as conn:
            conn.execute("SELECT 1").fetchone()
        db_ok = True
    except Exception as e:
        db_err = str(e)

    heartbeat_ok = last_beat > 0 and (age is not None and age < HEARTBEAT_STALE_SEC)
    healthy = socket_connected and heartbeat_ok and db_ok

    return (200 if healthy else 503), {
        "status": "ok" if healthy else "unhealthy",
        "socket_connected": socket_connected,
        "heartbeat_age_sec": round(age, 2) if age is not None else None,
        "heartbeat_stale_after_sec": HEARTBEAT_STALE_SEC,
        "db_ok": db_ok,
        "db_error": db_err,
    }


def heartbeat_loop():
    """Bump heartbeat timestamp while Socket Mode is connected."""
    global _heartbeat_ts
    while True:
        try:
            if _socket_handler is not None:
                client = getattr(_socket_handler, "client", None)
                if client is not None and getattr(client, "is_connected", lambda: False)():
                    with _heartbeat_lock:
                        _heartbeat_ts = time.time()
        except Exception as e:
            log.warning("heartbeat_loop error: %s", e)
        time.sleep(HEARTBEAT_INTERVAL_SEC)


class NotifyHandler(BaseHTTPRequestHandler):
    def do_POST(self):
        if self.path != "/notify":
            self.send_response(404)
            self.end_headers()
            return
        try:
            length = int(self.headers.get("Content-Length", 0))
            body = json.loads(self.rfile.read(length))
            event_type = body.get("event_type", "")
            payload = body.get("payload", {})
            if isinstance(payload, str):
                payload = json.loads(payload)
            threading.Thread(target=handle_notify, args=(event_type, payload), daemon=True).start()
            self.send_response(202)
            self.end_headers()
        except Exception as e:
            log.warning("Notify handler error: %s", e)
            self.send_response(400)
            self.end_headers()

    def do_GET(self):
        if self.path != "/healthz":
            self.send_response(404)
            self.end_headers()
            return
        code, report = _healthz_report()
        body = json.dumps(report).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass  # suppress per-request access logs


def start_http_listener():
    server = HTTPServer(("127.0.0.1", PORT), NotifyHandler)
    log.info("Internal notify listener on http://127.0.0.1:%d/notify", PORT)
    server.serve_forever()

# ── Escalation button handler ─────────────────────────────────────────────────

@app.action("escalation_decision")
def handle_escalation_decision(ack, body, say):
    ack()
    value = body.get("actions", [{}])[0].get("value", ":")
    report_id, decision = value.rsplit(":", 1)
    slack_user = body.get("user", {}).get("name", "unknown")

    # Run resolve-escalation.sh with list args (no shell=True)
    rc, stdout, stderr = run_script("resolve-escalation.sh", [report_id, decision, slack_user])

    # Update original message — replace buttons with resolved status
    channel = body["container"]["channel_id"]
    ts = body["container"]["message_ts"]
    decision_label = {"re_scope": "Re-scoped", "re_assign": "Re-assigned", "cancel": "Cancelled"}.get(decision, decision)

    try:
        app.client.chat_update(
            channel=channel,
            ts=ts,
            blocks=[
                {
                    "type": "section",
                    "text": {
                        "type": "mrkdwn",
                        "text": (
                            f":white_check_mark: *Escalation {report_id} — {decision_label}* by @{slack_user}\n"
                            + (f"```{stdout[:300]}```" if rc == 0 else f":x: Script error:\n```{stderr[:300]}```")
                        ),
                    },
                }
            ],
            text=f"Escalation {report_id} {decision_label}",
        )
    except Exception as e:
        log.warning("chat_update failed: %s", e)

    # Thread reply for confirmation
    if rc == 0:
        say(text=f"Resolved `{report_id}` as *{decision_label}*.", thread_ts=ts)
    else:
        say(text=f":x: `resolve-escalation.sh` failed (rc={rc}):\n```{stderr[:500]}```", thread_ts=ts)

# ── Slash command: /airl ──────────────────────────────────────────────────────

def _run_query(args: list[str]) -> str:
    rc, stdout, stderr = run_script("query.sh", args)
    return stdout if rc == 0 else f"Error: {stderr}"


@app.command("/airl")
def handle_airl_command(ack, command, respond):
    ack()
    text = (command.get("text") or "").strip()
    parts = text.split(None, 1)
    sub = parts[0].lower() if parts else "help"
    arg = parts[1] if len(parts) > 1 else ""

    if sub == "status":
        stats = _run_query(["stats"])
        queue = _run_query(["issue-queue", arg] if arg else ["issue-queue"])
        respond(text=f"```{stats}```\n```{queue[:2000]}```", response_type="ephemeral")

    elif sub == "queue":
        result = _run_query(["issue-queue", arg] if arg else ["issue-queue"])
        respond(text=f"```{result[:3000]}```", response_type="ephemeral")

    elif sub == "running":
        result = _run_query(["active-workers"])
        respond(text=f"```{result}```", response_type="ephemeral")

    elif sub == "escalations":
        result = _run_query(["escalations"])
        respond(text=f"```{result}```", response_type="ephemeral")

    elif sub == "versions":
        result = _run_query(["versions"])
        respond(text=f"```{result}```", response_type="ephemeral")

    elif sub == "request":
        if not arg:
            respond(text="Usage: `/airl request \"<description>\" [--project PROJECT]`", response_type="ephemeral")
            return
        # Parse optional --project flag
        project_flag = []
        desc = arg
        if "--project" in arg:
            idx = arg.index("--project")
            desc = arg[:idx].strip().strip('"')
            project_name = arg[idx + len("--project"):].strip()
            project_flag = ["--project", project_name]
        else:
            desc = arg.strip('"')

        rc, stdout, stderr = run_script("intake.sh", [desc] + project_flag)
        if rc == 0:
            respond(text=f":pencil: Feature request recorded:\n```{stdout[:1000]}```", response_type="ephemeral")
            try:
                app.client.chat_postMessage(channel=CHANNEL, text=f":pencil: New feature request from @{command['user_name']}:\n> {desc}")
            except Exception as e:
                log.warning("Could not post feature request to channel: %s", e)
        else:
            respond(text=f":x: `intake.sh` failed:\n```{stderr[:500]}```", response_type="ephemeral")

    else:  # help or unknown
        respond(
            text=(
                "*AIRL Workflow Bot — commands:*\n"
                "• `/airl status [project]` — overall stats + queue\n"
                "• `/airl queue [project]` — issue queue (up to 15 rows)\n"
                "• `/airl running` — active workers\n"
                "• `/airl escalations` — open escalations\n"
                "• `/airl versions` — current semver per project\n"
                "• `/airl request \"<desc>\" [--project P]` — submit a feature request\n"
                "• `/airl help` — this message"
            ),
            response_type="ephemeral",
        )

# ── Main ──────────────────────────────────────────────────────────────────────

if __name__ == "__main__":
    # Validate required env vars before starting
    for var in ("SLACK_BOT_TOKEN", "SLACK_APP_TOKEN"):
        if not os.environ.get(var):
            raise SystemExit(f"Missing required environment variable: {var}")

    # Start internal HTTP listener in background thread (serves /notify + /healthz)
    threading.Thread(target=start_http_listener, daemon=True).start()

    log.info("Starting AIRL Slack bot (Socket Mode)…")
    _socket_handler = SocketModeHandler(app, os.environ["SLACK_APP_TOKEN"])

    # Start heartbeat thread once the handler reference is in place
    threading.Thread(target=heartbeat_loop, daemon=True).start()

    _socket_handler.start()
