#!/usr/bin/env bash
# Resolve an open escalation — called by the Slack bot on button click.
# Usage: resolve-escalation.sh <report-id> <decision> <slack-user>
#
# decision: re_scope | re_assign | cancel
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

if [[ $# -lt 3 ]]; then
    echo "Usage: resolve-escalation.sh <report-id> <decision> <slack-user>"
    exit 1
fi

REPORT_ID="$1"
DECISION="$2"
SLACK_USER="$3"

case "$DECISION" in
    re_scope|re_assign|cancel) ;;
    *)
        echo "Error: Invalid decision '$DECISION'. Must be: re_scope, re_assign, cancel"
        exit 1
        ;;
esac

# Validate escalation exists and is open
ROW=$(sqlite3 "$DB" "SELECT report_id, issue_ref, worker_id FROM escalations WHERE report_id='$REPORT_ID' AND resolution_status='open';" 2>/dev/null)
if [[ -z "$ROW" ]]; then
    echo "Error: Escalation '$REPORT_ID' not found or already resolved."
    exit 1
fi

ISSUE_REF=$(sqlite3 "$DB" "SELECT issue_ref FROM escalations WHERE report_id='$REPORT_ID';")
WORKER_ID=$(sqlite3 "$DB" "SELECT worker_id FROM escalations WHERE report_id='$REPORT_ID';")

# Apply decision
case "$DECISION" in
    re_scope|re_assign)
        # Return issue to queue, idle the worker
        sqlite3 "$DB" <<SQL
BEGIN;
UPDATE issue_queue SET status='queued', assigned_to=NULL, updated_at=datetime('now')
    WHERE issue_ref='$ISSUE_REF';
UPDATE agents SET status='idle', updated_at=datetime('now')
    WHERE identity='$WORKER_ID';
UPDATE escalations SET resolution_status='resolved', resolved_at=datetime('now')
    WHERE report_id='$REPORT_ID';
COMMIT;
SQL
        ;;
    cancel)
        sqlite3 "$DB" <<SQL
BEGIN;
UPDATE issue_queue SET status='cancelled', updated_at=datetime('now')
    WHERE issue_ref='$ISSUE_REF';
UPDATE agents SET status='idle', updated_at=datetime('now')
    WHERE identity='$WORKER_ID';
UPDATE escalations SET resolution_status='resolved', resolved_at=datetime('now')
    WHERE report_id='$REPORT_ID';
COMMIT;
SQL
        ;;
esac

bash "$SCRIPT_DIR/audit-log.sh" "user:slack:$SLACK_USER" "escalation_resolve" "$REPORT_ID" \
    "Decision: $DECISION for $ISSUE_REF (via Slack)"

echo "Resolved: $REPORT_ID → $DECISION"
echo "Issue:    $ISSUE_REF"
echo "Worker:   $WORKER_ID idled"
