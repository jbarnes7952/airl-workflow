#!/usr/bin/env bash
# Mark the Director agent as idle in the workflow DB.
# Usage: unregister-director.sh <identity>
# Call this when a Director session ends.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

IDENTITY="${1:-}"
if [[ -z "$IDENTITY" ]]; then
    echo "Usage: unregister-director.sh <identity>" >&2
    exit 1
fi

sqlite3 "$DB" "
UPDATE agents SET status='idle', updated_at=datetime('now')
WHERE identity='$IDENTITY' AND user_id='$AIRL_USER';
"

echo "Director marked idle: $IDENTITY"
