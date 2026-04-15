#!/usr/bin/env bash
# Recover orphaned workflow state on director startup.
# Requeues issues assigned to gone workers and fails stale pending approvals.
# Called from register-director.sh.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

if [[ ! -f "$DB" ]]; then
    echo "No database at $DB — skipping recovery."
    exit 0
fi

echo "=== Recovery Check ==="

# Requeue issues assigned to workers that are no longer active
REQUEUED=$(db_exec "$DB" "
UPDATE issue_queue SET status='queued', assigned_to=NULL, updated_at=datetime('now')
WHERE status='assigned'
AND assigned_to NOT IN (SELECT identity FROM agents WHERE status='active')
RETURNING issue_ref;")

if [[ -n "$REQUEUED" ]]; then
    echo "Requeued orphaned issues:"
    echo "$REQUEUED" | sed 's/^/  /'
else
    echo "No orphaned assigned issues found."
fi

# Fail stale pending approval specs (pending for 2+ hours)
FAILED=$(db_exec "$DB" "
UPDATE approval_specs SET merge_status='failed'
WHERE merge_status='pending'
AND created_at < datetime('now', '-2 hours')
RETURNING spec_id;")

if [[ -n "$FAILED" ]]; then
    echo "Failed stale pending approvals:"
    echo "$FAILED" | sed 's/^/  /'
else
    echo "No stale pending approvals found."
fi

echo "Recovery check complete."
