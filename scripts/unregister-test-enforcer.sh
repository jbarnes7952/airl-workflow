#!/usr/bin/env bash
# Mark a Test Enforcer as idle in the workflow DB.
# Called automatically by post-te-unregister.sh hook when te-signoff.sh or te-reject.sh runs.
# May also be called manually as a safety net.
#
# Usage: unregister-test-enforcer.sh <identity>
# Example: unregister-test-enforcer.sh te-cairli-issue-042
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

IDENTITY="${1:-}"
if [[ -z "$IDENTITY" ]]; then
    echo "Usage: unregister-test-enforcer.sh <identity>" >&2
    exit 1
fi

sqlite3 "$DB" "
UPDATE agents
SET status='idle', updated_at=datetime('now')
WHERE identity='$IDENTITY';
"

bash "$SCRIPT_DIR/audit-log.sh" "$IDENTITY" "unregister" "$IDENTITY" "Test Enforcer marked idle" 2>/dev/null || true

echo "Test Enforcer unregistered: $IDENTITY → idle"
