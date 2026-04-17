#!/usr/bin/env bash
# Register a Supervisor agent in the workflow DB.
# Call this immediately after Agent(...) spawns a Supervisor.
#
# Usage: register-supervisor.sh <identity> [parent-identity] [project]
# Example: register-supervisor.sh supervisor-castle-perf director:workflow:jbarnes:01 AIRL_castle
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

IDENTITY="${1:-}"
if [[ -z "$IDENTITY" ]]; then
    echo "Usage: register-supervisor.sh <identity> [parent-identity] [project]" >&2
    exit 1
fi

PARENT="${2:-${DIRECTOR_ID:-}}"
PROJECT="${3:-}"

PROJECT_VAL="NULL"
[[ -n "$PROJECT" ]] && PROJECT_VAL="'$PROJECT'"

PARENT_VAL="NULL"
[[ -n "$PARENT" ]] && PARENT_VAL="'$PARENT'"

# ── Enforce one active Supervisor per project ───────────────────────────────
if [[ -n "$PROJECT" ]]; then
    EXISTING=$(db_exec "$DB" "
        SELECT identity FROM agents
        WHERE role='supervisor' AND project='$PROJECT' AND status='active'
          AND identity != '$IDENTITY';
    ")
    if [[ -n "$EXISTING" ]]; then
        echo "ERROR: Project '$PROJECT' already has an active supervisor: $EXISTING" >&2
        echo "Kill or unregister the existing supervisor first." >&2
        exit 1
    fi
fi

db_exec "$DB" "
BEGIN EXCLUSIVE;
INSERT OR IGNORE INTO agents (identity, user_id, role, project, status, arch, host, parent_identity, heartbeat_at)
    VALUES ('$IDENTITY', '$AIRL_USER', 'supervisor', $PROJECT_VAL, 'active', '$AIRL_ARCH', '$AIRL_HOST', $PARENT_VAL, datetime('now'));
UPDATE agents
    SET status='active', project=$PROJECT_VAL, parent_identity=$PARENT_VAL,
        heartbeat_at=datetime('now'), updated_at=datetime('now')
    WHERE identity='$IDENTITY' AND user_id='$AIRL_USER';
COMMIT;
"

echo "Supervisor registered: $IDENTITY (user=$AIRL_USER, parent=${PARENT:-none}, project=${PROJECT:-none})"

# Mac-only: relocate the supervisor's tmux pane into the dedicated supervisor
# session so the Director's session stays uncluttered. No-op off-Mac.
# Team name follows the convention that Mac's Director uses `hostname -s` as team_name.
if [[ "$(hostname -s 2>/dev/null)" == "Mac" ]]; then
    RELOCATE="$SCRIPT_DIR/hooks/relocate-supervisor-pane.sh"
    if [[ -x "$RELOCATE" ]]; then
        bash "$RELOCATE" "Mac" "$IDENTITY" >/dev/null 2>&1 || true
    fi
fi
