#!/usr/bin/env bash
# Approver sends a Fix Request to a Worker for trivial issues
# Usage: fix-request.sh <submission-id> <items>
#
# Items is a semicolon-separated list of specific fixes needed.
# The Worker addresses fixes in the same worktree and resubmits.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

if [[ $# -lt 2 ]]; then
    echo "Usage: fix-request.sh <submission-id> <items>"
    echo "  submission-id: Submission identifier (e.g., SUB-2026-001)"
    echo "  items:         Semicolon-separated list of fixes (e.g., 'Add missing docstring;Fix test name')"
    exit 1
fi

SUBMISSION_ID="$1"
ITEMS="$2"

# Read submission artifact
ARTIFACT_PATH="$ROOT_DIR/artifacts/submissions/$SUBMISSION_ID.md"
if [[ ! -f "$ARTIFACT_PATH" ]]; then
    echo "Error: Submission artifact not found at $ARTIFACT_PATH"
    exit 1
fi

# Parse fields
WORKER_ID=$(grep '| worker_id' "$ARTIFACT_PATH" | awk -F'|' '{print $3}' | xargs)
ISSUE_REF=$(grep '| issue_ref' "$ARTIFACT_PATH" | awk -F'|' '{print $3}' | xargs)
WORKTREE=$(grep '| worktree' "$ARTIFACT_PATH" | awk -F'|' '{print $3}' | xargs)

# Generate Fix Request ID
YEAR=$(date +%Y)
FIX_DIR="$ROOT_DIR/artifacts/fix-requests"
mkdir -p "$FIX_DIR"
EXISTING=$(find "$FIX_DIR" -maxdepth 1 -name "FIX-${YEAR}-*.md" 2>/dev/null | wc -l)
NEXT_ID=$((EXISTING + 1))
REQUEST_ID=$(printf "FIX-%s-%03d" "$YEAR" "$NEXT_ID")

# Convert semicolon-separated items to numbered list
NUMBERED_ITEMS=""
IFS=';' read -ra ITEM_ARRAY <<< "$ITEMS"
for i in "${!ITEM_ARRAY[@]}"; do
    NUMBERED_ITEMS+="$((i+1)). ${ITEM_ARRAY[$i]}"$'\n'
done

# Write Fix Request artifact
FIX_PATH="$FIX_DIR/$REQUEST_ID.md"

cat > "$FIX_PATH" << EOF
# Fix Request: $REQUEST_ID

| Field | Value |
|-------|-------|
| request_id | $REQUEST_ID |
| submission_type | code_change |
| worker_id | $WORKER_ID |
| issue_ref | $ISSUE_REF |
| worktree | $WORKTREE |
| resubmit_to | approver:workflow:01 |
| issued_at | $(date -Iseconds) |

## Items to Address

$NUMBERED_ITEMS

## Instructions

Address each item in the same worktree ($WORKTREE) and resubmit via:
  bash scripts/submit.sh $WORKER_ID $ISSUE_REF "<updated summary>" "<updated test results>"

The Critic will re-review the updated submission.
EOF

# Update submission artifact
sed -i "s/- \[ \] Decision: _(pending)_/- [x] Decision: FIX REQUEST ($REQUEST_ID)/" "$ARTIFACT_PATH"

bash "$SCRIPT_DIR/audit-log.sh" "approver:workflow:01" "fix-request" "$REQUEST_ID" "Fix request for $WORKER_ID on $ISSUE_REF"

# Reset worktree status back to active so Worker can continue
sqlite3 "$DB" "UPDATE worktrees SET status='active', updated_at=datetime('now') WHERE name='$WORKTREE' AND user_id='$AIRL_USER';"

echo "=== Fix Request Issued ==="
echo "Request ID:  $REQUEST_ID"
echo "Submission:  $SUBMISSION_ID"
echo "Worker:      $WORKER_ID"
echo "Issue:       $ISSUE_REF"
echo "Worktree:    $WORKTREE"
echo "Artifact:    $FIX_PATH"
echo ""
echo "Items:"
echo "$NUMBERED_ITEMS"
echo "Worker should fix these in the same worktree and resubmit."
