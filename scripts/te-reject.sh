#!/usr/bin/env bash
# Test Enforcer records a SENT-BACK decision with failure details.
# Run this when written tests fail and Worker must investigate/fix.
# Triggers auto-unregister via post-te-unregister.sh hook.
# Supervisor reads the artifact path to re-spawn the Worker with failure context.
#
# Usage: te-reject.sh <te-identity> <worker-id> <issue-ref> <failure-details>
# Example: te-reject.sh te-cairli-issue-042 worker:cairli:01 issue-042 "parse-int: sad path fails on empty string — exits 0 instead of returning Err"
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

if [[ $# -lt 4 ]]; then
    echo "Usage: te-reject.sh <te-identity> <worker-id> <issue-ref> <failure-details>"
    exit 1
fi

TE_IDENTITY="$1"
WORKER_ID="$2"
ISSUE_REF="$3"
FAILURES="$4"

# Update or insert TE record as sent-back, incrementing round
EXISTING=$(sqlite3 "$DB" "SELECT round FROM test_enforcement WHERE worker_id='$WORKER_ID' AND issue_ref='$ISSUE_REF' AND user_id='$AIRL_USER';" 2>/dev/null || echo "")

if [[ -n "$EXISTING" ]]; then
    sqlite3 "$DB" "
    UPDATE test_enforcement
    SET status='sent-back', failures='$FAILURES', te_identity='$TE_IDENTITY',
        round=round+1, updated_at=datetime('now')
    WHERE worker_id='$WORKER_ID' AND issue_ref='$ISSUE_REF' AND user_id='$AIRL_USER';
    "
else
    sqlite3 "$DB" "
    INSERT INTO test_enforcement (worker_id, issue_ref, te_identity, status, round, failures, user_id)
    VALUES ('$WORKER_ID', '$ISSUE_REF', '$TE_IDENTITY', 'sent-back', 1, '$FAILURES', '$AIRL_USER');
    "
fi

ROUND=$(sqlite3 "$DB" "SELECT round FROM test_enforcement WHERE worker_id='$WORKER_ID' AND issue_ref='$ISSUE_REF' AND user_id='$AIRL_USER';" 2>/dev/null || echo "1")

# Generate artifact
YEAR=$(date +%Y)
TE_DIR="$ROOT_DIR/artifacts/te-reports"
mkdir -p "$TE_DIR"
sqlite3 "$DB" "INSERT OR IGNORE INTO id_sequences (sequence_name, user_id, next_value) VALUES ('TE', '$AIRL_USER', 0);"
NEXT_ID=$(sqlite3 "$DB" "UPDATE id_sequences SET next_value=next_value+1 WHERE sequence_name='TE' AND user_id='$AIRL_USER' RETURNING next_value;")
TE_ID=$(printf "TE-%s-%s-%03d" "$AIRL_USER" "$YEAR" "$NEXT_ID")
ARTIFACT_PATH="$TE_DIR/$TE_ID.md"

cat > "$ARTIFACT_PATH" << EOF
# TE Report: $TE_ID

| Field | Value |
|-------|-------|
| te_id | $TE_ID |
| outcome | SENT-BACK |
| te_identity | $TE_IDENTITY |
| worker_id | $WORKER_ID |
| issue_ref | $ISSUE_REF |
| round | $ROUND |
| rejected_at | $(date -Iseconds) |

## Failure Details

$FAILURES

## What Worker Must Fix

The test(s) TE wrote are failing. Worker must investigate the implementation and
fix the underlying issue. The test files written by TE are already in the worktree
— do not delete them; fix the source so they pass.

After fixing, signal Supervisor with implementation-complete and TE will re-run.
EOF

sqlite3 "$DB" "UPDATE test_enforcement SET artifact_path='$ARTIFACT_PATH', updated_at=datetime('now') WHERE worker_id='$WORKER_ID' AND issue_ref='$ISSUE_REF' AND user_id='$AIRL_USER';"

bash "$SCRIPT_DIR/audit-log.sh" "$TE_IDENTITY" "te-reject" "$ISSUE_REF" "TE sent back to $WORKER_ID (round $ROUND)" 2>/dev/null || true

echo "=== TE Reject: $TE_ID ==="
echo "Outcome:  SENT-BACK"
echo "Worker:   $WORKER_ID"
echo "Issue:    $ISSUE_REF"
echo "Round:    $ROUND"
echo "Artifact: $ARTIFACT_PATH"
echo ""
echo "Supervisor: re-spawn Worker with artifact context: $ARTIFACT_PATH"
