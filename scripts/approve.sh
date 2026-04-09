#!/usr/bin/env bash
# Approver issues an Approval Spec and forwards to Merger
# Usage: approve.sh <submission-id> <critic-status> [approver-notes]
#
# Only call this after review.sh has recorded the Critic's analysis.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

if [[ $# -lt 2 ]]; then
    echo "Usage: approve.sh <submission-id> <critic-status> [approver-notes]"
    echo "  submission-id: Submission identifier (e.g., SUB-2026-001)"
    echo "  critic-status: approved | approved_with_advisory"
    echo "  approver-notes: Optional additional context for the Merger"
    exit 1
fi

SUBMISSION_ID="$1"
CRITIC_STATUS="$2"
APPROVER_NOTES="${3:-}"

# Validate critic status is not blocked (use escalate.sh for that)
if [[ "$CRITIC_STATUS" == "blocked" ]]; then
    echo "Error: Cannot approve a blocked submission. Use escalate.sh instead."
    exit 1
fi

# Read submission artifact to extract metadata
ARTIFACT_PATH="$ROOT_DIR/artifacts/submissions/$SUBMISSION_ID.md"
if [[ ! -f "$ARTIFACT_PATH" ]]; then
    echo "Error: Submission artifact not found at $ARTIFACT_PATH"
    exit 1
fi

# Parse fields from submission artifact
WORKER_ID=$(grep '| worker_id' "$ARTIFACT_PATH" | awk -F'|' '{print $3}' | xargs)
ISSUE_REF=$(grep '| issue_ref' "$ARTIFACT_PATH" | awk -F'|' '{print $3}' | xargs)
PROJECT=$(grep '| project' "$ARTIFACT_PATH" | head -1 | awk -F'|' '{print $3}' | xargs)
REPO=$(grep '| repo' "$ARTIFACT_PATH" | awk -F'|' '{print $3}' | xargs)
WORKTREE=$(grep '| worktree' "$ARTIFACT_PATH" | awk -F'|' '{print $3}' | xargs)
G3_DISPLAY=$(grep '| g3_verified' "$ARTIFACT_PATH" | awk -F'|' '{print $3}' | xargs)
BUMP_TYPE=$(grep '| bump_type' "$ARTIFACT_PATH" | awk -F'|' '{print $3}' | xargs)

# Extract summary and test results from artifact
SUMMARY=$(sed -n '/^## Summary$/,/^## /{/^## Summary$/d;/^## /d;p}' "$ARTIFACT_PATH" | sed '/^$/d')
TEST_RESULTS=$(sed -n '/^## Test Results$/,/^## /{/^## Test Results$/d;/^## /d;p}' "$ARTIFACT_PATH" | sed '/^$/d')

# Handle g3_verified for DB
if [[ "$G3_DISPLAY" == "N/A"* ]]; then
    G3_CLAUSE="NULL"
elif [[ "$G3_DISPLAY" == "1" ]]; then
    G3_CLAUSE="1"
else
    G3_CLAUSE="0"
fi

# Generate Approval Spec ID using DB sequence (no race conditions)
YEAR=$(date +%Y)
NEXT_ID=$(sqlite3 "$DB" "UPDATE id_sequences SET next_value=next_value+1 WHERE sequence_name='APPROVE' AND user_id='$AIRL_USER' RETURNING next_value;")
SPEC_ID=$(printf "APPROVE-%s-%s-%03d" "$AIRL_USER" "$YEAR" "$NEXT_ID")

# Escape single quotes for SQLite (double them)
SUMMARY_SQL="${SUMMARY//\'/\'\'}"
TEST_RESULTS_SQL="${TEST_RESULTS//\'/\'\'}"

# Insert Approval Spec into database
sqlite3 "$DB" "INSERT INTO approval_specs (spec_id, project, repo, worker_id, issue_ref, worktree, summary, test_results, g3_verified, critic_status, merge_status, user_id) VALUES ('$SPEC_ID', '$PROJECT', '$REPO', '$WORKER_ID', '$ISSUE_REF', '$WORKTREE', '$SUMMARY_SQL', '$TEST_RESULTS_SQL', $G3_CLAUSE, '$CRITIC_STATUS', 'pending', '$AIRL_USER');"

# Read Critic notes if review exists
REVIEW_PATH="$ROOT_DIR/artifacts/reviews/$SUBMISSION_ID-review.md"
CRITIC_SECTION=""
if [[ -f "$REVIEW_PATH" ]]; then
    CRITIC_SECTION=$(cat "$REVIEW_PATH")
fi

# Write Approval Spec artifact
APPROVAL_DIR="$ROOT_DIR/artifacts/approvals"
mkdir -p "$APPROVAL_DIR"
APPROVAL_PATH="$APPROVAL_DIR/$SPEC_ID.md"

cat > "$APPROVAL_PATH" << EOF
# Approval Spec: $SPEC_ID

| Field | Value |
|-------|-------|
| spec_id | $SPEC_ID |
| project | $PROJECT |
| repo | $REPO |
| worker_id | $WORKER_ID |
| issue_ref | $ISSUE_REF |
| worktree | $WORKTREE |
| g3_verified | $G3_DISPLAY |
| bump_type | $BUMP_TYPE |
| critic_status | $CRITIC_STATUS |
| approver_notes | ${APPROVER_NOTES:-None} |
| approved_at | $(date -Iseconds) |

## Summary

$SUMMARY

## Test Results

$TEST_RESULTS

## Docs Changed

_(Listed by Worker in submission)_

## Critic Review

$CRITIC_SECTION
EOF

sqlite3 "$DB" "UPDATE approval_specs SET artifact_path='$APPROVAL_PATH' WHERE spec_id='$SPEC_ID';"

# Update submission artifact
sed -i "s/- \[ \] Approver checklist complete/- [x] Approver checklist complete/" "$ARTIFACT_PATH"
sed -i "s/- \[ \] Decision: _(pending)_/- [x] Decision: APPROVED ($SPEC_ID)/" "$ARTIFACT_PATH"

bash "$SCRIPT_DIR/audit-log.sh" "approver:workflow:01" "approve" "$SPEC_ID" "Approved $ISSUE_REF ($CRITIC_STATUS)"

echo "=== Approval Spec Issued ==="
echo "Spec ID:       $SPEC_ID"
echo "Submission:    $SUBMISSION_ID"
echo "Worker:        $WORKER_ID"
echo "Issue:         $ISSUE_REF"
echo "Project:       $PROJECT"
echo "Worktree:      $WORKTREE"
echo "Critic:        $CRITIC_STATUS"
echo "Artifact:      $APPROVAL_PATH"
echo ""
echo "Merger can now process: bash scripts/merge.sh $SPEC_ID"
