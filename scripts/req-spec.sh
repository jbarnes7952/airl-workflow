#!/usr/bin/env bash
# Worker creates a Requirement Spec for a change needed in another repo
# Usage: req-spec.sh <worker-id> <target-repo> <reason> <proposed-change> <testing> [priority] [--block]
#
# One spec per target repo. Submitted to Approver for review.
# --block: Mark the Worker as blocked until this spec is resolved.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

if [[ $# -lt 5 ]]; then
    echo "Usage: req-spec.sh <worker-id> <target-repo> <reason> <proposed-change> <testing> [priority] [--block]"
    echo "  worker-id:       Worker identity (e.g., worker:cairli:01)"
    echo "  target-repo:     Target project (e.g., AIRL, CairLI, airline, AIRL_castle, airl_kafka_cli)"
    echo "  reason:          Why the change is needed (what breaks without it)"
    echo "  proposed-change: Description of the change with enough precision to act on"
    echo "  testing:         Tests already run that motivated this request"
    echo "  priority:        Blocking | High | Normal (default: Normal)"
    echo "  --block:         Mark this Worker as blocked on this spec"
    exit 1
fi

WORKER_ID="$1"
TARGET_REPO="$2"
REASON="$3"
PROPOSED_CHANGE="$4"
TESTING="$5"
PRIORITY="${6:-Normal}"
BLOCK_FLAG=""

# Check for --block in remaining args
for arg in "${@:6}"; do
    [[ "$arg" == "--block" ]] && BLOCK_FLAG="true"
done

# If priority was --block, fix it
if [[ "$PRIORITY" == "--block" ]]; then
    PRIORITY="Normal"
    BLOCK_FLAG="true"
fi

# Validate priority
case "$PRIORITY" in
    Blocking|High|Normal) ;;
    *) echo "Error: Invalid priority '$PRIORITY'. Must be: Blocking, High, or Normal"; exit 1 ;;
esac

# Validate Worker exists
WORKER_STATUS=$(db_exec "$DB" "SELECT status FROM agents WHERE identity='$WORKER_ID';")
if [[ -z "$WORKER_STATUS" ]]; then
    echo "Error: Worker '$WORKER_ID' not found."; exit 1
fi

# Get source repo
SOURCE_PROJECT=$(db_exec "$DB" "SELECT project FROM agents WHERE identity='$WORKER_ID';")
SOURCE_REPO="repos/$SOURCE_PROJECT"

# Validate target != source
if [[ "$TARGET_REPO" == "$SOURCE_PROJECT" ]]; then
    echo "Error: Target repo '$TARGET_REPO' is the same as the Worker's assigned repo."
    echo "Make changes within your own repo directly."; exit 1
fi

TARGET_PATH="repos/$TARGET_REPO"

# Generate Requirement Spec ID using DB sequence (no race conditions)
YEAR=$(date +%Y)
SPEC_DIR="$ROOT_DIR/artifacts/req-specs"
mkdir -p "$SPEC_DIR"
NEXT_ID=$(db_exec "$DB" "UPDATE id_sequences SET next_value=next_value+1 WHERE sequence_name='REQ' AND user_id='$AIRL_USER' RETURNING next_value;")
SPEC_ID=$(printf "REQ-%s-%s-%03d" "$AIRL_USER" "$YEAR" "$NEXT_ID")

# Insert into database
db_exec "$DB" "INSERT INTO req_specs (spec_id, requesting_agent, source_repo, target_repo, reason, proposed_change, priority, artifact_path, user_id) VALUES ('$SPEC_ID', '$WORKER_ID', '$SOURCE_REPO', '$TARGET_PATH', '$REASON', '$PROPOSED_CHANGE', '$PRIORITY', '$SPEC_DIR/$SPEC_ID.md', '$AIRL_USER');"

# Block the Worker if requested
if [[ -n "$BLOCK_FLAG" ]]; then
    db_exec "$DB" "$(cat <<SQL
INSERT INTO blocked_workers (worker_id, req_spec_id) VALUES ('$WORKER_ID', '$SPEC_ID');
UPDATE agents SET status='blocked', updated_at=datetime('now') WHERE identity='$WORKER_ID';
SQL
)"
fi

# Write artifact
cat > "$SPEC_DIR/$SPEC_ID.md" << EOF
# Requirement Spec: $SPEC_ID

| Field | Value |
|-------|-------|
| spec_id | $SPEC_ID |
| requesting_agent | $WORKER_ID |
| source_repo | $SOURCE_REPO |
| target_repo | $TARGET_PATH |
| priority | $PRIORITY |
| submitted_at | $(date -Iseconds) |

## Reason

$REASON

## Proposed Change

$PROPOSED_CHANGE

## Testing Performed

$TESTING
EOF

bash "$SCRIPT_DIR/audit-log.sh" "$WORKER_ID" "req-spec" "$SPEC_ID" "Req spec: $SOURCE_REPO → $TARGET_PATH ($PRIORITY)${BLOCK_FLAG:+, Worker blocked}"

# Slack notification — only when worker is blocked
if [[ -n "${SLACK_NOTIFY_ENABLED:-}" && -n "${BLOCK_FLAG:-}" ]]; then
    source "$SCRIPT_DIR/lib/slack-notify.sh" 2>/dev/null || true
    slack_notify "req_spec_block" \
        "{\"spec_id\":\"$SPEC_ID\",\"worker_id\":\"$WORKER_ID\",\"target_repo\":\"$TARGET_PATH\",\"priority\":\"$PRIORITY\"}"
fi

echo "=== Requirement Spec Created ==="
echo "Spec ID:     $SPEC_ID"
echo "Worker:      $WORKER_ID"
echo "Source:      $SOURCE_REPO"
echo "Target:      $TARGET_PATH"
echo "Priority:    $PRIORITY"
echo "Blocked:     ${BLOCK_FLAG:-no}"
echo "Artifact:    $SPEC_DIR/$SPEC_ID.md"
echo ""
echo "Routed to Approver for review."
