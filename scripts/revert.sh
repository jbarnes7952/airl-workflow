#!/usr/bin/env bash
# Revert a failed merge on a project's main branch
# Usage: revert.sh <approval-spec-id> <reason>
#
# Creates a revert commit on the target repo's main branch.
# Updates workflow state and notifies Supervisor.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

if [[ $# -lt 2 ]]; then
    echo "Usage: revert.sh <approval-spec-id> <reason>"
    echo "  approval-spec-id: The Approval Spec whose merge is being reverted"
    echo "  reason:           Why the revert is needed (e.g., 'post-merge test failure')"
    exit 1
fi

SPEC_ID="$1"
REASON="$2"

# Validate Approval Spec exists and was merged
MERGE_STATUS=$(db_exec "$DB" "SELECT merge_status FROM approval_specs WHERE spec_id='$SPEC_ID' AND user_id='$AIRL_USER';" 2>/dev/null)
if [[ -z "$MERGE_STATUS" ]]; then
    echo "Error: Approval Spec '$SPEC_ID' not found."; exit 1
fi
if [[ "$MERGE_STATUS" != "merged" ]]; then
    echo "Error: Approval Spec '$SPEC_ID' has status '$MERGE_STATUS' — can only revert merged specs."; exit 1
fi

PROJECT=$(db_exec "$DB" "SELECT project FROM approval_specs WHERE spec_id='$SPEC_ID' AND user_id='$AIRL_USER';")
REPO=$(db_exec "$DB" "SELECT repo FROM approval_specs WHERE spec_id='$SPEC_ID' AND user_id='$AIRL_USER';")
ISSUE_REF=$(db_exec "$DB" "SELECT issue_ref FROM approval_specs WHERE spec_id='$SPEC_ID' AND user_id='$AIRL_USER';")
WORKER_ID=$(db_exec "$DB" "SELECT worker_id FROM approval_specs WHERE spec_id='$SPEC_ID' AND user_id='$AIRL_USER';")
SUMMARY=$(db_exec "$DB" "SELECT summary FROM approval_specs WHERE spec_id='$SPEC_ID' AND user_id='$AIRL_USER';")

REPO_EXPANDED="${REPO/#\~/$HOME}"

echo "=== Revert: $SPEC_ID ==="
echo "Project:  $PROJECT"
echo "Repo:     $REPO_EXPANDED"
echo "Issue:    $ISSUE_REF"
echo "Reason:   $REASON"
echo ""
echo "The Merger should now:"
echo "  1. cd $REPO_EXPANDED"
echo "  2. Find the merge commit: git log --oneline -5"
echo "  3. Revert it: git revert <commit-hash>"
echo "  4. Use commit message: 'revert: $ISSUE_REF — $REASON'"
echo ""

# Update state: mark as failed, re-open issue, reactivate worker
db_exec "$DB" "$(cat <<SQL
UPDATE approval_specs SET merge_status='failed' WHERE spec_id='$SPEC_ID' AND user_id='$AIRL_USER';
UPDATE issue_queue SET status='assigned', updated_at=datetime('now') WHERE issue_ref='$ISSUE_REF' AND creator_id='$AIRL_USER';
SQL
)"

# Log the revert as an audit event
bash "$SCRIPT_DIR/audit-log.sh" "merger:workflow:01" "revert" "$SPEC_ID" "Reverted: $REASON" 2>/dev/null || true

# Create escalation for the revert
YEAR=$(date +%Y)
ESC_DIR="$ROOT_DIR/artifacts/escalations"
mkdir -p "$ESC_DIR"
NEXT_ID=$(db_exec "$DB" "UPDATE id_sequences SET next_value=next_value+1 WHERE sequence_name='ESC' AND user_id='$AIRL_USER' RETURNING next_value;" 2>/dev/null || echo "1")
REPORT_ID=$(printf "ESC-%s-%s-%03d" "$AIRL_USER" "$YEAR" "$NEXT_ID")

db_exec "$DB" "INSERT INTO escalations (report_id, submission_type, worker_id, issue_ref, reason, recommended_action, user_id) VALUES ('$REPORT_ID', 'code_change', '$WORKER_ID', '$ISSUE_REF', 'extensive_rework', 'user_decision', '$AIRL_USER');" 2>/dev/null || true

cat > "$ESC_DIR/$REPORT_ID.md" << EOF
# Revert Report: $REPORT_ID

| Field | Value |
|-------|-------|
| report_id | $REPORT_ID |
| approval_spec | $SPEC_ID |
| project | $PROJECT |
| issue_ref | $ISSUE_REF |
| worker_id | $WORKER_ID |
| reverted_at | $(date -Iseconds) |

## Reason for Revert

$REASON

## Original Change

$SUMMARY

## Status

- Approval Spec $SPEC_ID: marked as failed
- Issue $ISSUE_REF: re-opened (assigned)
- Supervisor should decide next steps: rework, re-scope, or cancel
EOF

echo "State updated:"
echo "  - $SPEC_ID: merged → failed"
echo "  - $ISSUE_REF: re-opened"
echo "  - Escalation $REPORT_ID created"
echo ""
echo "Supervisor should present this to the user for next steps."
