#!/usr/bin/env bash
# Approver escalates a submission to the Supervisor
# Usage: escalate.sh <submission-id> <reason> [critic-category] [recommended-action]
#
# reason: critic_block | extensive_rework | cross_repo | rejection
# critic-category: Named blocking category (required when reason=critic_block)
# recommended-action: re_scope | cancel | re_assign | user_decision (default: user_decision)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

if [[ $# -lt 2 ]]; then
    echo "Usage: escalate.sh <submission-id> <reason> [critic-category] [recommended-action]"
    echo "  submission-id:      Submission identifier (e.g., SUB-2026-001)"
    echo "  reason:             critic_block | extensive_rework | cross_repo | rejection"
    echo "  critic-category:    Blocking category (required for critic_block):"
    echo "                      Code: Correctness, Security, Ethos_Violation, Architectural_Regression,"
    echo "                            Breaking_Change, Deferred_Problem"
    echo "                      Spec: Unjustified, Poorly_Scoped, Duplicate, Ethos_Violation"
    echo "  recommended-action: re_scope | cancel | re_assign | user_decision (default: user_decision)"
    exit 1
fi

SUBMISSION_ID="$1"
REASON="$2"
CRITIC_CATEGORY="${3:-}"
RECOMMENDED_ACTION="${4:-user_decision}"

# Validate reason
case "$REASON" in
    critic_block|extensive_rework|cross_repo|rejection) ;;
    *)
        echo "Error: Invalid reason '$REASON'. Must be: critic_block, extensive_rework, cross_repo, or rejection"
        exit 1
        ;;
esac

# Validate recommended action
case "$RECOMMENDED_ACTION" in
    re_scope|cancel|re_assign|user_decision) ;;
    *)
        echo "Error: Invalid recommended-action '$RECOMMENDED_ACTION'. Must be: re_scope, cancel, re_assign, or user_decision"
        exit 1
        ;;
esac

# critic_block requires a category
if [[ "$REASON" == "critic_block" && -z "$CRITIC_CATEGORY" ]]; then
    echo "Error: critic-category is required when reason is critic_block."
    exit 1
fi

# Read submission artifact
ARTIFACT_PATH="$ROOT_DIR/artifacts/submissions/$SUBMISSION_ID.md"
if [[ ! -f "$ARTIFACT_PATH" ]]; then
    echo "Error: Submission artifact not found at $ARTIFACT_PATH"
    exit 1
fi

# Parse fields
WORKER_ID=$(grep '| worker_id' "$ARTIFACT_PATH" | awk -F'|' '{print $3}' | xargs)
ISSUE_REF=$(grep '| issue_ref' "$ARTIFACT_PATH" | awk -F'|' '{print $3}' | xargs)
SUB_TYPE=$(grep '| submission_type' "$ARTIFACT_PATH" | awk -F'|' '{print $3}' | xargs)

# Generate Escalation Report ID + insert atomically
YEAR=$(date +%Y)
ESC_DIR="$ROOT_DIR/artifacts/escalations"
mkdir -p "$ESC_DIR"

CRITIC_CAT_SQL=$(if [[ -n "$CRITIC_CATEGORY" ]]; then echo "'$CRITIC_CATEGORY'"; else echo "NULL"; fi)

NEXT_ID=$(db_exec "$DB" "UPDATE id_sequences SET next_value=next_value+1 WHERE sequence_name='ESC' AND user_id='$AIRL_USER' RETURNING next_value;")
REPORT_ID=$(printf "ESC-%s-%s-%03d" "$AIRL_USER" "$YEAR" "$NEXT_ID")

# Read Critic output if available
REVIEW_PATH="$ROOT_DIR/artifacts/reviews/$SUBMISSION_ID-review.md"
CRITIC_OUTPUT=""
if [[ -f "$REVIEW_PATH" ]]; then
    CRITIC_OUTPUT=$(cat "$REVIEW_PATH")
fi

# Insert escalation into database
db_exec "$DB" "INSERT INTO escalations (report_id, submission_type, worker_id, issue_ref, reason, critic_category, recommended_action, artifact_path, user_id) VALUES ('$REPORT_ID', '$SUB_TYPE', '$WORKER_ID', '$ISSUE_REF', '$REASON', $CRITIC_CAT_SQL, '$RECOMMENDED_ACTION', '$ESC_DIR/$REPORT_ID.md', '$AIRL_USER');"

# Write Escalation Report artifact
cat > "$ESC_DIR/$REPORT_ID.md" << EOF
# Escalation Report: $REPORT_ID

| Field | Value |
|-------|-------|
| report_id | $REPORT_ID |
| submission_type | $SUB_TYPE |
| worker_id | $WORKER_ID |
| issue_ref | $ISSUE_REF |
| escalation_reason | $REASON |
| critic_category | ${CRITIC_CATEGORY:-N/A} |
| recommended_action | $RECOMMENDED_ACTION |
| escalated_at | $(date -Iseconds) |

## Approver Assessment

This submission requires escalation because: **$REASON**
$(if [[ -n "$CRITIC_CATEGORY" ]]; then echo "Blocking category: **$CRITIC_CATEGORY**"; fi)

## Critic Output

$CRITIC_OUTPUT

## Recommended Action

**$RECOMMENDED_ACTION** — $(case "$RECOMMENDED_ACTION" in
    re_scope)    echo "Reduce scope and re-assign to the Worker" ;;
    cancel)      echo "Cancel the issue entirely" ;;
    re_assign)   echo "Assign to a different Worker or approach" ;;
    user_decision) echo "Present to user for decision" ;;
esac)
EOF

bash "$SCRIPT_DIR/audit-log.sh" "approver:workflow:01" "escalate" "$REPORT_ID" "Escalated $ISSUE_REF: $REASON ${CRITIC_CATEGORY:+($CRITIC_CATEGORY)}"

# Slack notification
if [[ -n "${SLACK_NOTIFY_ENABLED:-}" ]]; then
    source "$SCRIPT_DIR/lib/slack-notify.sh" 2>/dev/null || true
    _CAT="${CRITIC_CATEGORY:-}"
    slack_notify "escalation" \
        "{\"report_id\":\"$REPORT_ID\",\"submission_id\":\"$SUBMISSION_ID\",\"issue_ref\":\"$ISSUE_REF\",\"worker_id\":\"$WORKER_ID\",\"reason\":\"$REASON\",\"critic_category\":\"$_CAT\",\"recommended_action\":\"$RECOMMENDED_ACTION\"}"
fi

# Update submission artifact
sedi "s/- \[ \] Decision: _(pending)_/- [x] Decision: ESCALATED ($REPORT_ID)/" "$ARTIFACT_PATH"

echo "=== Escalation Report ==="
echo "Report ID:          $REPORT_ID"
echo "Submission:         $SUBMISSION_ID"
echo "Worker:             $WORKER_ID"
echo "Issue:              $ISSUE_REF"
echo "Reason:             $REASON"
echo "Critic Category:    ${CRITIC_CATEGORY:-N/A}"
echo "Recommended Action: $RECOMMENDED_ACTION"
echo "Artifact:           $ESC_DIR/$REPORT_ID.md"
echo ""
echo "Supervisor should present this to the user for decision."
