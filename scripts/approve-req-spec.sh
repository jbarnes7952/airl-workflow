#!/usr/bin/env bash
# Approver approves a Requirement Spec and forwards to Supervisor for dispatch
# Usage: approve-req-spec.sh <req-spec-id> <critic-status> [approver-notes]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

if [[ $# -lt 2 ]]; then
    echo "Usage: approve-req-spec.sh <req-spec-id> <critic-status> [approver-notes]"
    echo "  req-spec-id:   Requirement Spec ID (e.g., REQ-2026-001)"
    echo "  critic-status: approved | approved_with_advisory"
    echo "  approver-notes: Optional context for Supervisor"
    exit 1
fi

SPEC_ID="$1"
CRITIC_STATUS="$2"
APPROVER_NOTES="${3:-}"

if [[ "$CRITIC_STATUS" == "blocked" ]]; then
    echo "Error: Cannot approve a blocked spec. Use escalate.sh instead."; exit 1
fi

# Validate spec exists (scoped to this user)
SPEC_STATUS=$(sqlite3 "$DB" "SELECT status FROM req_specs WHERE spec_id='$SPEC_ID' AND user_id='$AIRL_USER';")
if [[ -z "$SPEC_STATUS" ]]; then
    echo "Error: Requirement Spec '$SPEC_ID' not found."; exit 1
fi
if [[ "$SPEC_STATUS" != "pending_review" ]]; then
    echo "Error: Spec '$SPEC_ID' is not pending review (status: $SPEC_STATUS)."; exit 1
fi

# Get spec details
REQUESTING=$(sqlite3 "$DB" "SELECT requesting_agent FROM req_specs WHERE spec_id='$SPEC_ID' AND user_id='$AIRL_USER';")
TARGET=$(sqlite3 "$DB" "SELECT target_repo FROM req_specs WHERE spec_id='$SPEC_ID' AND user_id='$AIRL_USER';")

# Update status to approved
sqlite3 "$DB" "UPDATE req_specs SET status='approved', updated_at=datetime('now') WHERE spec_id='$SPEC_ID' AND user_id='$AIRL_USER';"

# Generate approval record using DB sequence (no race conditions)
YEAR=$(date +%Y)
APPROVAL_DIR="$ROOT_DIR/artifacts/req-specs"
mkdir -p "$APPROVAL_DIR"
NEXT_ID=$(sqlite3 "$DB" "UPDATE id_sequences SET next_value=next_value+1 WHERE sequence_name='REQ' AND user_id='$AIRL_USER' RETURNING next_value;")
APPROVAL_ID=$(printf "REQ-APPROVE-%s-%s-%03d" "$AIRL_USER" "$YEAR" "$NEXT_ID")

cat >> "$APPROVAL_DIR/$SPEC_ID.md" << EOF

---

## Approval

| Field | Value |
|-------|-------|
| approval_id | $APPROVAL_ID |
| critic_status | $CRITIC_STATUS |
| approver_notes | ${APPROVER_NOTES:-None} |
| approved_at | $(date -Iseconds) |

Forwarded to Supervisor for dispatch to $TARGET.
EOF

echo "=== Requirement Spec Approved ==="
echo "Spec:        $SPEC_ID"
echo "Approval:    $APPROVAL_ID"
echo "Requesting:  $REQUESTING"
echo "Target:      $TARGET"
echo "Critic:      $CRITIC_STATUS"
echo ""
echo "Supervisor should dispatch this to the $TARGET Worker."
