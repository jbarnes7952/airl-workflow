#!/usr/bin/env bash
# Claude Code Stop-hook: report this agent's last-turn token usage to ATC.
#
# Wired under .claude/settings.local.json -> Stop -> hooks. Claude Code
# pipes JSON to stdin describing the turn: we need `session_id` and
# `transcript_path`. The transcript is a JSONL file whose most recent
# `type == "assistant"` entry with a populated `message.usage` block
# gives us the four token counts.
#
# Failures are swallowed — a broken ATC must never block the agent.

set -euo pipefail

_hook_dir="$(cd "$(dirname "$0")" && pwd)"
# shellcheck disable=SC1091
source "$_hook_dir/../lib/load-config.sh"

ATC_MCP_URL="${ATC_MCP_URL:-http://192.168.0.135:8765/sse}"

# Derive the POST /agent_usage URL from ATC_MCP_URL (same pattern the
# D-branch heartbeat loop uses: strip /sse, append /agent_usage).
base="${ATC_MCP_URL%/sse}"
base="${base%/}"
usage_url="${base}/agent_usage"

# Resolve a bearer: prefer the per-subagent ephemeral bearer the parent
# minted (ATC_CHILD_TOKEN), else ATC_ROLE-targeted lookup, else first
# matching role env-var/file.
#
# ATC_ROLE lets non-director sessions identify themselves so
# the director token file isn't used by mistake. Set ATC_ROLE=overseer
# (etc.) in your shell before starting Claude for non-director sessions.
token="${ATC_CHILD_TOKEN-}"
if [ -z "$token" ]; then
    _tokens_dir="${AIRL_TOKENS_DIR:-$HOME/.config/airl/tokens}"
    # ATC_ROLE explicit override — avoids misidentification
    if [ -n "${ATC_ROLE-}" ]; then
        _var="ATC_$(printf '%s' "$ATC_ROLE" | tr '[:lower:]' '[:upper:]')_TOKEN"
        _val="${!_var-}"
        if [ -n "$_val" ]; then
            token="$_val"
        elif [ -r "$_tokens_dir/$ATC_ROLE" ]; then
            token="$(tr -d '\r\n' <"$_tokens_dir/$ATC_ROLE")"
        fi
    fi
fi
if [ -z "$token" ]; then
    _tokens_dir="${AIRL_TOKENS_DIR:-$HOME/.config/airl/tokens}"
    for role in director overseer supervisor worker critic researcher test-enforcer; do
        var="ATC_$(printf '%s' "$role" | tr '[:lower:]' '[:upper:]')_TOKEN"
        val="${!var-}"
        if [ -n "$val" ]; then token="$val"; break; fi
        file="$_tokens_dir/$role"
        if [ -r "$file" ]; then token="$(tr -d '\r\n' <"$file")"; break; fi
    done
fi
[ -n "$token" ] || exit 0

# Capture stdin before the heredoc consumes it (python3 - reads code from
# stdin via <<'PY', so the original hook JSON must be saved first).
hook_json=$(cat)

# Parse stdin JSON + transcript with Python (no jq dependency).
HOOK_JSON="$hook_json" python3 - "$usage_url" "$token" <<'PY' >/dev/null 2>&1 || true
import json, os, sys, urllib.request

usage_url, token = sys.argv[1], sys.argv[2]
try:
    hook_in = json.loads(os.environ.get("HOOK_JSON", "{}"))
except Exception:
    sys.exit(0)

transcript = hook_in.get("transcript_path") or ""
session_id = hook_in.get("session_id") or ""
if not transcript or not os.path.isfile(transcript):
    sys.exit(0)

# Walk the JSONL from the bottom; find the most recent assistant entry
# whose message.usage has any non-zero token count. Also capture that
# entry's uuid for the turn-dedup key.
usage, turn_uuid = None, None
with open(transcript, "rb") as f:
    lines = f.readlines()
for raw in reversed(lines):
    try:
        row = json.loads(raw)
    except Exception:
        continue
    if row.get("type") != "assistant":
        continue
    msg = row.get("message") or {}
    u = msg.get("usage") or {}
    if not u:
        continue
    usage = u
    turn_uuid = row.get("uuid") or msg.get("id") or ""
    break

if usage is None or not turn_uuid:
    sys.exit(0)

body = json.dumps({
    "input_tokens":                int(usage.get("input_tokens") or 0),
    "output_tokens":               int(usage.get("output_tokens") or 0),
    "cache_read_input_tokens":     int(usage.get("cache_read_input_tokens") or 0),
    "cache_creation_input_tokens": int(usage.get("cache_creation_input_tokens") or 0),
    "session_id": session_id,
    "turn_uuid":  f"{session_id}:{turn_uuid}" if session_id else turn_uuid,
}).encode("utf-8")

req = urllib.request.Request(
    usage_url, data=body, method="POST",
    headers={
        "Content-Type":  "application/json",
        "Authorization": f"Bearer {token}",
    },
)
try:
    urllib.request.urlopen(req, timeout=5).read()
except Exception:
    pass
PY
exit 0
