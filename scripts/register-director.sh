#!/usr/bin/env bash
# Register the Director agent as active in the workflow DB.
# Usage: register-director.sh <identity>
# Example: register-director.sh director:workflow:jbarnes:01
#
# Call this at the start of a Director session. The Director's identity
# then becomes the parent_identity for any Supervisors it spawns.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

IDENTITY="${1:-}"
if [[ -z "$IDENTITY" ]]; then
    echo "Usage: register-director.sh <identity>" >&2
    echo "Example: register-director.sh director:workflow:${AIRL_USER}:01" >&2
    exit 1
fi

db_exec "$DB" "
BEGIN EXCLUSIVE;
INSERT OR IGNORE INTO agents (identity, user_id, role, status, arch, host, heartbeat_at)
    VALUES ('$IDENTITY', '$AIRL_USER', 'director', 'active', '$AIRL_ARCH', '$AIRL_HOST', datetime('now'));
UPDATE agents SET status='active', heartbeat_at=datetime('now'), updated_at=datetime('now')
    WHERE identity='$IDENTITY' AND user_id='$AIRL_USER';
COMMIT;
"

# Run recovery check (requeue orphaned issues, fail stale approvals)
bash "$SCRIPT_DIR/recover.sh" 2>/dev/null || echo "WARNING: recovery check failed (non-fatal)." >&2

# Create a checkpoint backup at session start
bash "$SCRIPT_DIR/backup-db.sh" 2>/dev/null || echo "WARNING: session backup failed (non-fatal)." >&2

echo "Director registered: $IDENTITY (user=$AIRL_USER)"
echo "Set DIRECTOR_ID=$IDENTITY in your session so Supervisors inherit the parent link."
echo "  export DIRECTOR_ID=$IDENTITY"
