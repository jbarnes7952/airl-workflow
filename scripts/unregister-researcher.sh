#!/usr/bin/env bash
# Mark a Researcher as idle in the workflow DB.
# Call this after the Researcher has sent its output and been shut down.
#
# Usage: unregister-researcher.sh <identity>
# Example: unregister-researcher.sh researcher:workflow:tbarnes:01
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

IDENTITY="${1:-}"
if [[ -z "$IDENTITY" ]]; then
    echo "Usage: unregister-researcher.sh <identity>" >&2
    exit 1
fi

sqlite3 "$DB" "
UPDATE agents
SET status='idle', updated_at=datetime('now')
WHERE identity='$IDENTITY';
"

bash "$SCRIPT_DIR/audit-log.sh" "$IDENTITY" "unregister" "$IDENTITY" "Researcher marked idle" 2>/dev/null || true

echo "Researcher unregistered: $IDENTITY → idle"
