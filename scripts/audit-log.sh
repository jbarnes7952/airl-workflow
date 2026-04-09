#!/usr/bin/env bash
# Record an entry in the audit log
# Usage: audit-log.sh <actor> <action> <target> [detail]
#
# Called by other scripts to record state transitions.
# Also usable directly for manual audit entries.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

if [[ $# -lt 3 ]]; then
    echo "Usage: audit-log.sh <actor> <action> <target> [detail]"
    echo "  actor:  Agent identity (e.g., supervisor:workflow:01) or 'system'"
    echo "  action: What happened (dispatch, submit, review, approve, merge, escalate, revert, unblock, etc.)"
    echo "  target: What was acted on (issue ref, spec ID, worktree name, etc.)"
    echo "  detail: Optional human-readable description"
    exit 1
fi

ACTOR="${1}@${AIRL_USER}"
ACTION="$2"
TARGET="$3"
DETAIL="${4:-}"

# Escape single quotes for SQL
DETAIL_ESC="${DETAIL//\'/\'\'}"
ACTOR_ESC="${ACTOR//\'/\'\'}"
TARGET_ESC="${TARGET//\'/\'\'}"

sqlite3 "$DB" "INSERT INTO audit_log (actor, action, target, detail) VALUES ('$ACTOR_ESC', '$ACTION', '$TARGET_ESC', '$DETAIL_ESC');"
