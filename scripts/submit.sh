#!/usr/bin/env bash
# Worker submits completed work
# Usage: submit.sh <worker-id> <issue-ref> <summary> <test-results> [g3-verified]
#
# Slice 1: submits directly to Merger (no Approver gate yet)
# Slice 2 will route through Approver + Critic
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"

if [[ $# -lt 4 ]]; then
    echo "Usage: submit.sh <worker-id> <issue-ref> <summary> <test-results> [g3-verified]"
    echo "  worker-id:    Worker identity (e.g., worker:cairli:01)"
    echo "  issue-ref:    Issue identifier (e.g., issue-42)"
    echo "  summary:      One-paragraph description of the change"
    echo "  test-results: Summary of test runs and coverage"
    echo "  g3-verified:  1 if g3 compiler was used, 0 if not, omit for AIRL"
    exit 1
fi

WORKER_ID="$1"
ISSUE_REF="$2"
SUMMARY="$3"
TEST_RESULTS="$4"
G3_VERIFIED="${5:-}"

# Validate Worker exists and is active
WORKER_STATUS=$(sqlite3 "$DB" "SELECT status FROM agents WHERE identity='$WORKER_ID';")
if [[ -z "$WORKER_STATUS" ]]; then
    echo "Error: Worker '$WORKER_ID' not found."
    exit 1
fi
if [[ "$WORKER_STATUS" != "active" ]]; then
    echo "Error: Worker '$WORKER_ID' is not active (status: $WORKER_STATUS)."
    exit 1
fi

# Validate issue is assigned to this Worker
ASSIGNED=$(sqlite3 "$DB" "SELECT assigned_to FROM issue_queue WHERE issue_ref='$ISSUE_REF';")
if [[ "$ASSIGNED" != "$WORKER_ID" ]]; then
    echo "Error: Issue '$ISSUE_REF' is not assigned to '$WORKER_ID' (assigned to: $ASSIGNED)."
    exit 1
fi

# Get issue and worktree details
PROJECT=$(sqlite3 "$DB" "SELECT project FROM issue_queue WHERE issue_ref='$ISSUE_REF';")
REPO=$(sqlite3 "$DB" "SELECT repo FROM worktrees WHERE issue_ref='$ISSUE_REF' AND worker_id='$WORKER_ID';")
WORKTREE=$(sqlite3 "$DB" "SELECT name FROM worktrees WHERE issue_ref='$ISSUE_REF' AND worker_id='$WORKER_ID';")

# Mark worktree as submitted
sqlite3 "$DB" "UPDATE worktrees SET status='submitted', updated_at=datetime('now') WHERE name='$WORKTREE';"

# Generate Approval Spec ID
YEAR=$(date +%Y)
NEXT_ID=$(sqlite3 "$DB" "SELECT COALESCE(MAX(CAST(SUBSTR(spec_id, 13) AS INTEGER)), 0) + 1 FROM approval_specs WHERE spec_id LIKE 'APPROVE-$YEAR-%';")
SPEC_ID=$(printf "APPROVE-%s-%03d" "$YEAR" "$NEXT_ID")

# Handle g3_verified
if [[ -z "$G3_VERIFIED" ]]; then
    G3_CLAUSE="NULL"
else
    G3_CLAUSE="$G3_VERIFIED"
fi

# Create Approval Spec (Slice 1: skip Critic, auto-approve)
sqlite3 "$DB" "INSERT INTO approval_specs (spec_id, project, repo, worker_id, issue_ref, worktree, summary, test_results, g3_verified, critic_status, merge_status) VALUES ('$SPEC_ID', '$PROJECT', '$REPO', '$WORKER_ID', '$ISSUE_REF', '$WORKTREE', '$SUMMARY', '$TEST_RESULTS', $G3_CLAUSE, 'approved', 'pending');"

# Write artifact
ARTIFACT_DIR="$ROOT_DIR/artifacts/approvals"
mkdir -p "$ARTIFACT_DIR"
ARTIFACT_PATH="$ARTIFACT_DIR/$SPEC_ID.md"

cat > "$ARTIFACT_PATH" << EOF
# Approval Spec: $SPEC_ID

| Field | Value |
|-------|-------|
| spec_id | $SPEC_ID |
| project | $PROJECT |
| repo | $REPO |
| worker_id | $WORKER_ID |
| issue_ref | $ISSUE_REF |
| worktree | $WORKTREE |
| g3_verified | ${G3_VERIFIED:-N/A} |
| critic_status | approved |
| approved_at | $(date -Iseconds) |

## Summary

$SUMMARY

## Test Results

$TEST_RESULTS
EOF

sqlite3 "$DB" "UPDATE approval_specs SET artifact_path='$ARTIFACT_PATH' WHERE spec_id='$SPEC_ID';"

echo "=== Submission Summary ==="
echo "Worker:        $WORKER_ID"
echo "Issue:         $ISSUE_REF"
echo "Project:       $PROJECT"
echo "Worktree:      $WORKTREE"
echo "Approval Spec: $SPEC_ID"
echo "Artifact:      $ARTIFACT_PATH"
echo ""
echo "Merger can now process: bash scripts/merge.sh $SPEC_ID"
