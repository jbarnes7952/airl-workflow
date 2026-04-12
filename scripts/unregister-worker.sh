#!/usr/bin/env bash
# Unregister a Worker agent (set status=idle) in the workflow DB.
# Call this after a Worker completes and reports back.
#
# Usage: unregister-worker.sh <identity>
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

IDENTITY="${1:-}"
if [[ -z "$IDENTITY" ]]; then
    echo "Usage: unregister-worker.sh <identity>" >&2
    exit 1
fi

sqlite3 "$DB" "
UPDATE agents SET status='idle', updated_at=datetime('now')
WHERE identity='$IDENTITY' AND user_id='$AIRL_USER';"

echo "Worker unregistered: $IDENTITY → idle"
