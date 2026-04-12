#!/usr/bin/env bash
# Approver records Critic review results for a submission
# Usage: review.sh <submission-id> <critic-status> [critic-notes-file]
#
# critic-status: "approved" | "approved_with_advisory" | "blocked"
# critic-notes-file: path to file containing Critic's analysis (optional, reads from stdin if omitted)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

if [[ $# -lt 2 ]]; then
    echo "Usage: review.sh <submission-id> <critic-status> [critic-notes-file]"
    echo "  submission-id:    Submission identifier (e.g., SUB-2026-001)"
    echo "  critic-status:    approved | approved_with_advisory | blocked"
    echo "  critic-notes-file: Path to Critic analysis file (reads stdin if omitted)"
    exit 1
fi

SUBMISSION_ID="$1"
CRITIC_STATUS="$2"
NOTES_FILE="${3:-}"

# Validate critic status
case "$CRITIC_STATUS" in
    approved|approved_with_advisory|blocked) ;;
    *)
        echo "Error: Invalid critic-status '$CRITIC_STATUS'. Must be: approved, approved_with_advisory, or blocked"
        exit 1
        ;;
esac

# Read Critic notes
if [[ -n "$NOTES_FILE" && -f "$NOTES_FILE" ]]; then
    CRITIC_NOTES=$(cat "$NOTES_FILE")
elif [[ -n "$NOTES_FILE" ]]; then
    echo "Error: Notes file '$NOTES_FILE' not found."
    exit 1
else
    CRITIC_NOTES="(No detailed notes provided)"
fi

# Find the submission artifact
ARTIFACT_PATH="$ROOT_DIR/artifacts/submissions/$SUBMISSION_ID.md"
if [[ ! -f "$ARTIFACT_PATH" ]]; then
    echo "Error: Submission artifact not found at $ARTIFACT_PATH"
    exit 1
fi

# Write review artifact
REVIEW_DIR="$ROOT_DIR/artifacts/reviews"
mkdir -p "$REVIEW_DIR"
REVIEW_PATH="$REVIEW_DIR/$SUBMISSION_ID-review.md"

cat > "$REVIEW_PATH" << EOF
# Critic Review: $SUBMISSION_ID

**Reviewed at:** $(date -Iseconds)
**Status:** $CRITIC_STATUS

## Critic Analysis

$CRITIC_NOTES

## Routing Decision

$(if [[ "$CRITIC_STATUS" == "blocked" ]]; then
    echo "**BLOCKED** — Escalate to Supervisor via: bash scripts/escalate.sh $SUBMISSION_ID"
elif [[ "$CRITIC_STATUS" == "approved_with_advisory" ]]; then
    echo "**APPROVED WITH ADVISORY** — Approve via: bash scripts/approve.sh $SUBMISSION_ID approved_with_advisory"
else
    echo "**APPROVED** — Approve via: bash scripts/approve.sh $SUBMISSION_ID approved"
fi)
EOF

bash "$SCRIPT_DIR/audit-log.sh" "critic:workflow:01" "review" "$SUBMISSION_ID" "Critic status: $CRITIC_STATUS"

# Slack notification — only for blocked (approved reviews are low-signal noise)
if [[ -n "${SLACK_NOTIFY_ENABLED:-}" && "$CRITIC_STATUS" == "blocked" ]]; then
    source "$SCRIPT_DIR/lib/slack-notify.sh" 2>/dev/null || true
    slack_notify "critic_block" \
        "{\"submission_id\":\"$SUBMISSION_ID\",\"critic_status\":\"$CRITIC_STATUS\"}"
fi

# Update submission artifact with review status
sedi "s/- \[ \] Critic review complete/- [x] Critic review complete ($CRITIC_STATUS)/" "$ARTIFACT_PATH"

echo "=== Review Recorded ==="
echo "Submission:    $SUBMISSION_ID"
echo "Critic Status: $CRITIC_STATUS"
echo "Review:        $REVIEW_PATH"
echo ""

case "$CRITIC_STATUS" in
    approved)
        echo "Critic: No blocking or advisory findings."
        echo "Next: bash scripts/approve.sh $SUBMISSION_ID approved"
        ;;
    approved_with_advisory)
        echo "Critic: Advisory findings recorded (non-blocking)."
        echo "Next: bash scripts/approve.sh $SUBMISSION_ID approved_with_advisory"
        ;;
    blocked)
        echo "Critic: BLOCKING findings detected."
        echo "Next: bash scripts/escalate.sh $SUBMISSION_ID"
        echo "  OR for trivial fixes: bash scripts/fix-request.sh $SUBMISSION_ID <items>"
        ;;
esac
