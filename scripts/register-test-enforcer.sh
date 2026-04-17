#!/usr/bin/env bash
# Register a Test Enforcer agent in the workflow DB.
# Called automatically by post-agent-spawn.sh hook when a te-* agent is spawned.
# May also be called manually as a safety net.
#
# Usage: register-test-enforcer.sh <identity> [parent-supervisor-identity] [project]
# Example: register-test-enforcer.sh te-cairli-issue-042 supervisor-cairli CairLI
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

IDENTITY="${1:-}"
if [[ -z "$IDENTITY" ]]; then
    echo "Usage: register-test-enforcer.sh <identity> [parent-supervisor-identity] [project]" >&2
    exit 1
fi

PARENT="${2:-${SESSION_SUPERVISOR_ID:-${DIRECTOR_ID:-}}}"
PROJECT="${3:-}"

PROJECT_VAL="NULL"
[[ -n "$PROJECT" ]] && PROJECT_VAL="'$PROJECT'"

PARENT_VAL="NULL"
[[ -n "$PARENT" ]] && PARENT_VAL="'$PARENT'"

sqlite3 "$DB" "
BEGIN EXCLUSIVE;
INSERT OR IGNORE INTO agents (identity, user_id, role, project, status, arch, host, parent_identity, heartbeat_at)
    VALUES ('$IDENTITY', '$AIRL_USER', 'test-enforcer', $PROJECT_VAL, 'active', '$AIRL_ARCH', '$AIRL_HOST', $PARENT_VAL, datetime('now'));
UPDATE agents
    SET status='active', project=$PROJECT_VAL, parent_identity=$PARENT_VAL,
        heartbeat_at=datetime('now'), updated_at=datetime('now')
    WHERE identity='$IDENTITY' AND user_id='$AIRL_USER';
COMMIT;
"

bash "$SCRIPT_DIR/audit-log.sh" "$IDENTITY" "register" "$IDENTITY" "Test Enforcer registered (parent=${PARENT:-none}, project=${PROJECT:-none})" 2>/dev/null || true

echo "Test Enforcer registered: $IDENTITY (user=$AIRL_USER, parent=${PARENT:-none}, project=${PROJECT:-none})"
