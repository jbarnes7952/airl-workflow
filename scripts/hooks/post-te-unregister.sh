#!/usr/bin/env bash
# Claude Code PostToolUse hook: auto-unregister the Test Enforcer when te-signoff.sh
# or te-reject.sh completes.
#
# Fires after every Bash tool call. If the command ran te-signoff.sh or te-reject.sh,
# finds the active test-enforcer agent in the DB and marks it idle. The Supervisor no
# longer needs to call unregister-test-enforcer.sh explicitly.
#
# Receives full event JSON on stdin: {"tool_name": "Bash", "tool_input": {"command": "..."}, ...}
# Exit 0 always (this hook never blocks).

set -euo pipefail

DB="/mnt/b6d8b397-9fc1-42ac-a0da-8664a73d4ee9/airl-workflow/db/workflow.db"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

INPUT="$(cat)"

TOOL_NAME="$(echo "$INPUT" | python3 -c "
import sys, json
d = json.load(sys.stdin)
print(d.get('tool_name', ''))
" 2>/dev/null || echo "")"

if [[ "$TOOL_NAME" != "Bash" ]]; then
    exit 0
fi

COMMAND="$(echo "$INPUT" | python3 -c "
import sys, json
d = json.load(sys.stdin)
ti = d.get('tool_input', {})
print(ti.get('command', d.get('command', '')))
" 2>/dev/null || echo "")"

# Only fire when te-signoff.sh or te-reject.sh was called
if ! echo "$COMMAND" | grep -qE "te-(signoff|reject)\.sh"; then
    exit 0
fi

AIRL_USER="${AIRL_USER:-$(whoami)}"

# Find the active test-enforcer
IDENTITY="$(sqlite3 "$DB" "
    SELECT identity FROM agents
    WHERE role='test-enforcer' AND status='active' AND user_id='$AIRL_USER'
    LIMIT 1;
" 2>/dev/null || echo "")"

if [[ -z "$IDENTITY" ]]; then
    exit 0  # No active TE — nothing to do
fi

ACTION="$(echo "$COMMAND" | grep -oE "te-(signoff|reject)" | head -1 || echo "te-complete")"

bash "$SCRIPT_DIR/../unregister-test-enforcer.sh" "$IDENTITY" 2>/dev/null && \
    echo "[post-te-unregister] Test Enforcer $IDENTITY auto-unregistered ($ACTION completed)" || \
    echo "[post-te-unregister] WARNING: failed to unregister $IDENTITY" >&2

exit 0
