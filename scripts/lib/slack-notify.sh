#!/usr/bin/env bash
# Slack notification bridge — fire-and-forget, never fails the calling script.
# Usage: source this file, then call: slack_notify <event_type> <json_payload>
#
# Requires: SLACK_NOTIFY_ENABLED=1 and the bot running on localhost:$SLACK_NOTIFY_PORT

SLACK_NOTIFY_PORT="${SLACK_NOTIFY_PORT:-7655}"

slack_notify() {
    local event_type="$1"
    local payload="$2"

    [[ -n "${SLACK_NOTIFY_ENABLED:-}" ]] || return 0

    local body
    body=$(printf '{"event_type":"%s","payload":%s}' "$event_type" "$payload")

    curl -s -X POST \
        -H "Content-Type: application/json" \
        -d "$body" \
        --connect-timeout 1 \
        --max-time 2 \
        "http://localhost:${SLACK_NOTIFY_PORT}/notify" \
        >/dev/null 2>&1 || true
}
