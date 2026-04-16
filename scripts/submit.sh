#!/usr/bin/env bash
# Worker submits completed work to the Approver for review
# Usage: submit.sh <worker-id> <issue-ref> <summary> <test-results> <bump-type> [g3-verified] [worktree]
#
# Records the submission and routes it to the Approver + Critic review gate.
# The Approver then decides: approve → Merger, fix request → Worker, or escalate → Supervisor.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

if [[ $# -lt 5 ]]; then
    echo "Usage: submit.sh <worker-id> <issue-ref> <summary> <test-results> <bump-type> [g3-verified] [worktree]"
    echo "  worker-id:    Worker identity (e.g., worker:cairli:01)"
    echo "  issue-ref:    Issue identifier (e.g., issue-42)"
    echo "  summary:      One-paragraph description of the change"
    echo "  test-results: Summary of test runs and coverage"
    echo "  bump-type:    patch | minor | major (semver bump on acceptance)"
    echo "  g3-verified:  1 if g3 compiler was used, 0 if not, omit for AIRL"
    echo "  worktree:     Explicit worktree name override (for batch submissions)"
    exit 1
fi

WORKER_ID="$1"
ISSUE_REF="$2"
SUMMARY="$3"
TEST_RESULTS="$4"
BUMP_TYPE="$5"
G3_VERIFIED="${6:-}"
WORKTREE_OVERRIDE="${7:-}"

# Extract project name (lowercase) from worker identity for SQL filtering.
# Worker ID format: worker:{project_lower}:{user}:{arch}:{instance}
WORKER_PROJECT_LOWER=$(echo "$WORKER_ID" | cut -d: -f2)

# Validate bump type
case "$BUMP_TYPE" in
    patch|minor|major) ;;
    *) echo "Error: Invalid bump-type '$BUMP_TYPE'. Must be: patch, minor, or major"; exit 1 ;;
esac

# Validate Worker exists and is active (scoped to this user)
WORKER_STATUS=$(db_exec "$DB" "SELECT status FROM agents WHERE identity='$WORKER_ID' AND user_id='$AIRL_USER';")
if [[ -z "$WORKER_STATUS" ]]; then
    echo "Error: Worker '$WORKER_ID' not found."
    exit 1
fi
if [[ "$WORKER_STATUS" != "active" ]]; then
    echo "Error: Worker '$WORKER_ID' is not active (status: $WORKER_STATUS)."
    exit 1
fi

# Validate issue is assigned to this Worker (filter by project to avoid issue_ref collision across projects)
ASSIGNED=$(db_exec "$DB" "SELECT assigned_to FROM issue_queue WHERE issue_ref='$ISSUE_REF' AND LOWER(project)='$WORKER_PROJECT_LOWER' AND worker_user_id='$AIRL_USER';")
if [[ "$ASSIGNED" != "$WORKER_ID" ]]; then
    echo "Error: Issue '$ISSUE_REF' is not assigned to '$WORKER_ID' (assigned to: $ASSIGNED)."
    exit 1
fi

# Get issue and worktree details
PROJECT=$(db_exec "$DB" "SELECT project FROM issue_queue WHERE issue_ref='$ISSUE_REF' AND LOWER(project)='$WORKER_PROJECT_LOWER' AND worker_user_id='$AIRL_USER';")
REPO=$(db_exec "$DB" "SELECT repo FROM worktrees WHERE issue_ref='$ISSUE_REF' AND worker_id='$WORKER_ID' AND user_id='$AIRL_USER';")
WORKTREE=$(db_exec "$DB" "SELECT name FROM worktrees WHERE issue_ref='$ISSUE_REF' AND worker_id='$WORKER_ID' AND user_id='$AIRL_USER';")

# Apply explicit override if provided
if [[ -n "${WORKTREE_OVERRIDE:-}" ]]; then
    WORKTREE="$WORKTREE_OVERRIDE"
elif [[ -z "$WORKTREE" ]]; then
    # Fallback: find any active/submitted worktree for this worker on the same project
    WORKTREE=$(db_exec "$DB" "SELECT w.name FROM worktrees w JOIN issue_queue iq ON w.issue_ref=iq.issue_ref WHERE w.worker_id='$WORKER_ID' AND w.user_id='$AIRL_USER' AND w.status IN ('active','submitted') AND LOWER(iq.project)='$WORKER_PROJECT_LOWER' LIMIT 1;")
fi

if [[ -z "$WORKTREE" ]]; then
    echo "Warning: No worktree found for worker '$WORKER_ID' and issue '$ISSUE_REF'. Proceeding without worktree."
fi

# Mark worktree as submitted + allocate submission ID atomically
YEAR=$(date +%Y)
SUB_DIR="$ROOT_DIR/artifacts/submissions"
mkdir -p "$SUB_DIR"
if [[ -n "$WORKTREE" ]]; then
    db_exec "$DB" "UPDATE worktrees SET status='submitted', updated_at=datetime('now') WHERE name='$WORKTREE' AND user_id='$AIRL_USER';"
fi
NEXT_ID=$(db_exec "$DB" "UPDATE id_sequences SET next_value=next_value+1 WHERE sequence_name='SUB' AND user_id='$AIRL_USER' RETURNING next_value;")
SUBMISSION_ID=$(printf "SUB-%s-%s-%03d" "$AIRL_USER" "$YEAR" "$NEXT_ID")

# Handle g3_verified
if [[ -z "$G3_VERIFIED" ]]; then
    G3_DISPLAY="N/A (repos/AIRL)"
else
    G3_DISPLAY="$G3_VERIFIED"
fi

# Write submission artifact for the Approver to review
ARTIFACT_DIR="$ROOT_DIR/artifacts/submissions"
mkdir -p "$ARTIFACT_DIR"
ARTIFACT_PATH="$ARTIFACT_DIR/$SUBMISSION_ID.md"

cat > "$ARTIFACT_PATH" << EOF
# Submission: $SUBMISSION_ID

| Field | Value |
|-------|-------|
| submission_id | $SUBMISSION_ID |
| submission_type | code_change |
| project | $PROJECT |
| repo | $REPO |
| worker_id | $WORKER_ID |
| issue_ref | $ISSUE_REF |
| worktree | $WORKTREE |
| g3_verified | $G3_DISPLAY |
| bump_type | $BUMP_TYPE |
| submitted_at | $(date -Iseconds) |

## Summary

$SUMMARY

## Test Results

$TEST_RESULTS

## Review Status

- [ ] Critic review complete
- [ ] Approver checklist complete
- [ ] Decision: _(pending)_
EOF

bash "$SCRIPT_DIR/audit-log.sh" "$WORKER_ID" "submit" "$ISSUE_REF" "Submitted as $SUBMISSION_ID"

# Slack notification
if [[ -n "${SLACK_NOTIFY_ENABLED:-}" ]]; then
    source "$SCRIPT_DIR/lib/slack-notify.sh" 2>/dev/null || true
    slack_notify "submit" \
        "{\"submission_id\":\"$SUBMISSION_ID\",\"worker_id\":\"$WORKER_ID\",\"issue_ref\":\"$ISSUE_REF\",\"project\":\"$PROJECT\"}"
fi

echo "=== Submission Recorded ==="
echo "Submission: $SUBMISSION_ID"
echo "Worker:     $WORKER_ID"
echo "Issue:      $ISSUE_REF"
echo "Project:    $PROJECT"
echo "Worktree:   $WORKTREE"
echo "Artifact:   $ARTIFACT_PATH"
echo ""
echo "Routed to Approver for review."
echo "Next steps:"
echo "  1. Approver invokes Critic: bash scripts/review.sh $SUBMISSION_ID"
echo "  2. Approver decides: approve.sh / fix-request.sh / escalate.sh"
