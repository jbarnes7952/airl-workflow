#!/usr/bin/env bash
# Test Enforcer records a PASSED decision for a Worker's submission.
# Run this after all tests pass. Triggers auto-unregister via post-te-unregister.sh hook.
# Supervisor may then proceed to call submit.sh (pre-submit-te-gate hook will allow it).
#
# Usage: te-signoff.sh <te-identity> <worker-id> <issue-ref> <tests-written-summary>
# Example: te-signoff.sh te-cairli-issue-042 worker:cairli:01 issue-042 "Added 5 tests: 3 happy, 2 sad path"
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

if [[ $# -lt 4 ]]; then
    echo "Usage: te-signoff.sh <te-identity> <worker-id> <issue-ref> <tests-written-summary>"
    exit 1
fi

TE_IDENTITY="$1"
WORKER_ID="$2"
ISSUE_REF="$3"
TESTS_SUMMARY="$4"

# Update or insert TE record as passed
EXISTING=$(sqlite3 "$DB" "SELECT round FROM test_enforcement WHERE worker_id='$WORKER_ID' AND issue_ref='$ISSUE_REF' AND user_id='$AIRL_USER';" 2>/dev/null || echo "")

if [[ -n "$EXISTING" ]]; then
    sqlite3 "$DB" "
    UPDATE test_enforcement
    SET status='passed', tests_written='$TESTS_SUMMARY', te_identity='$TE_IDENTITY',
        failures=NULL, updated_at=datetime('now')
    WHERE worker_id='$WORKER_ID' AND issue_ref='$ISSUE_REF' AND user_id='$AIRL_USER';
    "
else
    sqlite3 "$DB" "
    INSERT INTO test_enforcement (worker_id, issue_ref, te_identity, status, round, tests_written, user_id)
    VALUES ('$WORKER_ID', '$ISSUE_REF', '$TE_IDENTITY', 'passed', 1, '$TESTS_SUMMARY', '$AIRL_USER');
    "
fi

# Generate artifact ID
YEAR=$(date +%Y)
TE_DIR="$ROOT_DIR/artifacts/te-reports"
mkdir -p "$TE_DIR"
sqlite3 "$DB" "INSERT OR IGNORE INTO id_sequences (sequence_name, user_id, next_value) VALUES ('TE', '$AIRL_USER', 0);"
NEXT_ID=$(sqlite3 "$DB" "UPDATE id_sequences SET next_value=next_value+1 WHERE sequence_name='TE' AND user_id='$AIRL_USER' RETURNING next_value;")
TE_ID=$(printf "TE-%s-%s-%03d" "$AIRL_USER" "$YEAR" "$NEXT_ID")
ARTIFACT_PATH="$TE_DIR/$TE_ID.md"

ROUND=$(sqlite3 "$DB" "SELECT round FROM test_enforcement WHERE worker_id='$WORKER_ID' AND issue_ref='$ISSUE_REF' AND user_id='$AIRL_USER';" 2>/dev/null || echo "1")

cat > "$ARTIFACT_PATH" << EOF
# TE Report: $TE_ID

| Field | Value |
|-------|-------|
| te_id | $TE_ID |
| outcome | PASSED |
| te_identity | $TE_IDENTITY |
| worker_id | $WORKER_ID |
| issue_ref | $ISSUE_REF |
| round | $ROUND |
| signed_off_at | $(date -Iseconds) |

## Tests Written

$TESTS_SUMMARY

## Result

All tests compiled and passed. Submission cleared for Critic review.
EOF

# Update artifact path in DB
sqlite3 "$DB" "UPDATE test_enforcement SET artifact_path='$ARTIFACT_PATH', updated_at=datetime('now') WHERE worker_id='$WORKER_ID' AND issue_ref='$ISSUE_REF' AND user_id='$AIRL_USER';"

bash "$SCRIPT_DIR/audit-log.sh" "$TE_IDENTITY" "te-signoff" "$ISSUE_REF" "TE passed for $WORKER_ID — $TESTS_SUMMARY" 2>/dev/null || true

echo "=== TE Sign-Off: $TE_ID ==="
echo "Outcome:  PASSED"
echo "Worker:   $WORKER_ID"
echo "Issue:    $ISSUE_REF"
echo "Round:    $ROUND"
echo "Artifact: $ARTIFACT_PATH"
echo ""
echo "Supervisor may now call: bash scripts/submit.sh $WORKER_ID $ISSUE_REF ..."
