#!/usr/bin/env bash
# Register a Worker agent in the workflow DB.
# Call this immediately after Agent(...) spawns a Worker.
#
# Usage: register-worker.sh <identity> <parent-supervisor-identity> [project]
# Example: register-worker.sh worker-dialect supervisor-airvault-av03 AirVault
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

IDENTITY="${1:-}"
PARENT="${2:-}"
PROJECT="${3:-}"

if [[ -z "$IDENTITY" || -z "$PARENT" ]]; then
    echo "Usage: register-worker.sh <identity> <parent-supervisor-identity> [project]" >&2
    exit 1
fi

PROJECT_VAL="NULL"
[[ -n "$PROJECT" ]] && PROJECT_VAL="'$PROJECT'"

# Resolve PARENT to the supervisor's dashboard identity (the 'identity' column in agents).
# The caller may pass a canonical role:project:user:arch format or a dashboard name.
# Resolution: exact match wins; fall back to GLOB substring match against the
# project-suffix of each active supervisor identity (after stripping 'supervisor-').
# GLOB is used instead of LIKE to avoid wildcard-escaping issues with % and _.
# Single quotes are doubled to prevent SQL injection.
if [[ -n "$PARENT" ]]; then
    PARENT_ESC="${PARENT//\'/\'\'}"
    RESOLVED=$(db_exec "$DB" "
        SELECT identity FROM agents
        WHERE role='supervisor' AND status='active'
          AND (identity='$PARENT_ESC'
               OR '$PARENT_ESC' GLOB '*'||REPLACE(identity,'supervisor-','')||'*')
        ORDER BY (identity='$PARENT_ESC') DESC
        LIMIT 1;" 2>/dev/null || echo "")
    [[ -n "$RESOLVED" ]] && PARENT="$RESOLVED"
fi

# Escape PARENT for use in INSERT/UPDATE (covers the raw-input fallback path)
PARENT_ESC="${PARENT//\'/\'\'}"

db_exec "$DB" "
BEGIN EXCLUSIVE;
INSERT OR IGNORE INTO agents (identity, user_id, role, project, status, arch, host, parent_identity, heartbeat_at)
    VALUES ('$IDENTITY', '$AIRL_USER', 'worker', $PROJECT_VAL, 'active', '$AIRL_ARCH', '$AIRL_HOST', '$PARENT_ESC', datetime('now'));
UPDATE agents
    SET status='active', project=$PROJECT_VAL, parent_identity='$PARENT_ESC',
        heartbeat_at=datetime('now'), updated_at=datetime('now')
    WHERE identity='$IDENTITY' AND user_id='$AIRL_USER';
COMMIT;
"

echo "Worker registered: $IDENTITY (user=$AIRL_USER, parent=$PARENT, project=${PROJECT:-none})"
