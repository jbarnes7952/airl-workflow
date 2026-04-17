#!/usr/bin/env bash
# PostToolUse hook: fire Slack notification when an issue is marked completed via sqlite3.
#
# Fires after every Bash tool call. Checks if the command updated issue_queue
# status to 'completed' and sends a Slack notification if so.
#
# Exit 0 always — this hook never blocks.

set -euo pipefail

INPUT="$(cat)"

# Only process Bash tool calls
TOOL_NAME="$(echo "$INPUT" | python3 -c "
import sys, json
d = json.load(sys.stdin)
print(d.get('tool_name', ''))
" 2>/dev/null || echo "")"

[[ "$TOOL_NAME" == "Bash" ]] || exit 0

# Extract the command
CMD="$(echo "$INPUT" | python3 -c "
import sys, json
d = json.load(sys.stdin)
print(d.get('tool_input', {}).get('command', ''))
" 2>/dev/null || echo "")"

# Must be a sqlite3 call updating status to completed
echo "$CMD" | grep -q "issue_queue" || exit 0
echo "$CMD" | grep -q "status.*completed\|completed.*status" || exit 0

# Extract issue_ref(s) — look for issue_ref='...' or issue_ref IN (...)
ISSUE_REFS="$(echo "$CMD" | python3 -c "
import sys, re
cmd = sys.stdin.read()
# Match single: issue_ref='xxx' or issue_ref = 'xxx'
singles = re.findall(r\"issue_ref\s*=\s*'([^']+)'\", cmd)
# Match IN list: issue_ref IN ('a','b')
in_lists = re.findall(r\"issue_ref\s+IN\s*\(([^)]+)\)\", cmd, re.IGNORECASE)
refs = list(singles)
for lst in in_lists:
    refs += re.findall(r\"'([^']+)'\", lst)
print('\n'.join(set(refs)))
" 2>/dev/null || echo "")"

[[ -n "$ISSUE_REFS" ]] || exit 0

SLACK_PORT="${SLACK_NOTIFY_PORT:-7655}"

while IFS= read -r ISSUE_REF; do
    [[ -z "$ISSUE_REF" ]] && continue

    # Look up project and title from DB
    DB_PATH="$(cd "$(dirname "$0")/../.." && pwd)/db/workflow.db"
    INFO="$(sqlite3 "$DB_PATH" "SELECT project, title FROM issue_queue WHERE issue_ref='$ISSUE_REF' LIMIT 1;" 2>/dev/null || echo "|")"
    PROJECT="$(echo "$INFO" | cut -d'|' -f1)"
    TITLE="$(echo "$INFO" | cut -d'|' -f2)"

    PAYLOAD=$(python3 -c "
import json, sys
print(json.dumps({
    'issue_ref': sys.argv[1],
    'project':   sys.argv[2],
    'title':     sys.argv[3],
    'user':      'jbarnes',
    'summary':   'Merged to main'
}))
" "$ISSUE_REF" "$PROJECT" "$TITLE" 2>/dev/null)

    curl -s -X POST \
        -H "Content-Type: application/json" \
        -d "{\"event_type\":\"merge\",\"payload\":$PAYLOAD}" \
        --connect-timeout 1 --max-time 2 \
        "http://localhost:${SLACK_PORT}/notify" \
        >/dev/null 2>&1 || true

    echo "[post-issue-complete] Slack notified: $ISSUE_REF ($PROJECT)"
done <<< "$ISSUE_REFS"

exit 0
