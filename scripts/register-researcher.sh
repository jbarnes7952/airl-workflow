#!/usr/bin/env bash
# Register a Researcher agent in the workflow DB.
# Call this immediately after Agent(...) spawns a Researcher.
#
# Usage: register-researcher.sh <identity> [parent-identity]
# Example: register-researcher.sh researcher:workflow:tbarnes:01 director:workflow:tbarnes:01
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

IDENTITY="${1:-}"
if [[ -z "$IDENTITY" ]]; then
    echo "Usage: register-researcher.sh <identity> [parent-identity]" >&2
    exit 1
fi

PARENT="${2:-${DIRECTOR_ID:-}}"

PARENT_VAL="NULL"
[[ -n "$PARENT" ]] && PARENT_VAL="'$PARENT'"

sqlite3 "$DB" "
BEGIN EXCLUSIVE;
INSERT OR IGNORE INTO agents (identity, user_id, role, project, status, arch, host, parent_identity, heartbeat_at)
    VALUES ('$IDENTITY', '$AIRL_USER', 'researcher', NULL, 'active', '$AIRL_ARCH', '$AIRL_HOST', $PARENT_VAL, datetime('now'));
UPDATE agents
    SET status='active', parent_identity=$PARENT_VAL,
        heartbeat_at=datetime('now'), updated_at=datetime('now')
    WHERE identity='$IDENTITY' AND user_id='$AIRL_USER';
COMMIT;
"

bash "$SCRIPT_DIR/audit-log.sh" "$IDENTITY" "register" "$IDENTITY" "Researcher registered (parent=${PARENT:-none})" 2>/dev/null || true

echo "Researcher registered: $IDENTITY (user=$AIRL_USER, parent=${PARENT:-none})"
