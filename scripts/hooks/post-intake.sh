#!/usr/bin/env bash
# post-intake.sh — Called by intake.sh after a spec is ingested and issues created.
# Handles Slack notification. Exit 0 always — never blocks the caller.
#
# Usage: post-intake.sh <spec_id> <project> <issue_titles_newline_separated>
set -euo pipefail

SPEC_ID="${1:-}"
PROJECT="${2:-unknown}"
ISSUES_TEXT="${3:-}"

[[ -n "$SPEC_ID" ]] || exit 0
[[ -n "${SLACK_NOTIFY_ENABLED:-}" ]] || exit 0

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
source "$SCRIPT_DIR/lib/slack-notify.sh" 2>/dev/null || exit 0

ISSUE_COUNT=0
ISSUES_JSON='[]'
if [[ -n "$ISSUES_TEXT" ]]; then
    ISSUES_JSON=$(printf '%s' "$ISSUES_TEXT" | python3 -c "
import sys, json
lines = [l.strip() for l in sys.stdin if l.strip()]
print(json.dumps(lines))
" 2>/dev/null || echo '[]')
    ISSUE_COUNT=$(printf '%s' "$ISSUES_TEXT" | grep -c '.' || true)
fi

slack_notify "intake" \
    "{\"spec_id\":\"$SPEC_ID\",\"project\":\"$PROJECT\",\"issue_count\":$ISSUE_COUNT,\"issues\":$ISSUES_JSON}"
exit 0
