#!/usr/bin/env bash
# Mark a Supervisor as idle in the workflow DB.
# Call this after receiving shutdown_approved from a Supervisor.
#
# Usage: unregister-supervisor.sh <identity>
# Example: unregister-supervisor.sh supervisor-castle-perf
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

IDENTITY="${1:-}"
if [[ -z "$IDENTITY" ]]; then
    echo "Usage: unregister-supervisor.sh <identity>" >&2
    exit 1
fi

sqlite3 "$DB" "
UPDATE agents
SET status='idle', updated_at=datetime('now')
WHERE identity='$IDENTITY';
"

echo "Supervisor unregistered: $IDENTITY → idle"
