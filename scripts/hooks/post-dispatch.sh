#!/usr/bin/env bash
# post-dispatch.sh — Called by dispatch.sh after an issue is dispatched or queued.
# Handles Slack notification. Exit 0 always — never blocks the caller.
#
# Usage: post-dispatch.sh <event> <issue_ref> <project> <priority> <title> [extra_json_fields]
#   event: "assigned" or "queued"
#   extra_json_fields: optional additional JSON fields (e.g. "\"worker_id\":\"...\",\"blocked_by\":\"...\"")
set -euo pipefail

EVENT="${1:-}"
ISSUE_REF="${2:-}"
PROJECT="${3:-}"
PRIORITY="${4:-50}"
TITLE="${5:-}"
EXTRA="${6:-}"

[[ -n "$ISSUE_REF" ]] || exit 0
[[ -n "${SLACK_NOTIFY_ENABLED:-}" ]] || exit 0

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
source "$SCRIPT_DIR/lib/slack-notify.sh" 2>/dev/null || exit 0

_TITLE_ESC="${TITLE//\"/\\\"}"
PAYLOAD="{\"issue_ref\":\"$ISSUE_REF\",\"project\":\"$PROJECT\",\"priority\":$PRIORITY,\"title\":\"$_TITLE_ESC\""
[[ -n "$EXTRA" ]] && PAYLOAD="$PAYLOAD,$EXTRA"
PAYLOAD="$PAYLOAD}"

slack_notify "dispatch_${EVENT}" "$PAYLOAD"
exit 0
