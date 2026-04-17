#!/usr/bin/env bash
# Merger processes an Approval Spec — squash merge, test, clean up
# Usage: merge.sh <approval-spec-id> [--failed]
#
# --failed: Record a merge failure without attempting the merge (for post-test failures)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

if [[ $# -lt 1 ]]; then
    echo "Usage: merge.sh <approval-spec-id> [--failed]"
    exit 1
fi

SPEC_ID="$1"
FAILED="${2:-}"

# Validate Approval Spec exists and is pending
SPEC_ROW=$(db_exec "$DB" "SELECT spec_id, project, repo, worker_id, issue_ref, worktree, merge_status FROM approval_specs WHERE spec_id='$SPEC_ID' AND user_id='$AIRL_USER';" 2>/dev/null)
if [[ -z "$SPEC_ROW" ]]; then
    echo "Error: Approval Spec '$SPEC_ID' not found."
    exit 1
fi

MERGE_STATUS=$(db_exec "$DB" "SELECT merge_status FROM approval_specs WHERE spec_id='$SPEC_ID' AND user_id='$AIRL_USER';")
if [[ "$MERGE_STATUS" != "pending" ]]; then
    echo "Error: Approval Spec '$SPEC_ID' is not pending (status: $MERGE_STATUS)."
    exit 1
fi

PROJECT=$(db_exec "$DB" "SELECT project FROM approval_specs WHERE spec_id='$SPEC_ID' AND user_id='$AIRL_USER';")
REPO=$(db_exec "$DB" "SELECT repo FROM approval_specs WHERE spec_id='$SPEC_ID' AND user_id='$AIRL_USER';")
WORKER_ID=$(db_exec "$DB" "SELECT worker_id FROM approval_specs WHERE spec_id='$SPEC_ID' AND user_id='$AIRL_USER';")
ISSUE_REF=$(db_exec "$DB" "SELECT issue_ref FROM approval_specs WHERE spec_id='$SPEC_ID' AND user_id='$AIRL_USER';")
WORKTREE=$(db_exec "$DB" "SELECT worktree FROM approval_specs WHERE spec_id='$SPEC_ID' AND user_id='$AIRL_USER';")

if [[ "$FAILED" == "--failed" ]]; then
    # Record failure
    db_exec "$DB" "UPDATE approval_specs SET merge_status='failed' WHERE spec_id='$SPEC_ID';"
    echo "Merge FAILED for $SPEC_ID. Supervisor notified."
    echo "Worker $WORKER_ID may need to remediate issue $ISSUE_REF."
    exit 1
fi

# ── AIRL FIXPOINT GATE ──────────────────────────────────────────────────────
# For AIRL: refuse to merge unless fixpoint_verified=1 is recorded.
# Exception: docs/tooling-only commits (no changes to src/, bootstrap/, Cargo.toml,
# or Cargo.lock) do not require a fixpoint rebuild. The same logic as the git
# pre-push hook — if no compiler files changed, fixpoint is not relevant.
if [[ "$PROJECT" == "AIRL" ]]; then
    AIRL_REPO="$HOME/repos/AIRL"
    # Detect whether this merge touched compiler-relevant files.
    # Check the diff between HEAD~1 and HEAD (works after squash-merge is committed).
    # grep exits 1 on no match — capture to a variable instead of pipefailing.
    CHANGED_FILES=$(git -C "$AIRL_REPO" diff --name-only HEAD~1 HEAD 2>/dev/null || true)
    COMPILER_FILES_CHANGED=$(echo "$CHANGED_FILES" | grep -cE '^(src/|bootstrap/|Cargo\.toml|Cargo\.lock)' || true)
    if [[ "${COMPILER_FILES_CHANGED:-0}" -eq 0 ]]; then
        echo "✓ AIRL fixpoint skipped — no compiler files changed (docs/tooling-only commit)"
        db_exec "$DB" "UPDATE approval_specs SET fixpoint_verified=1 WHERE spec_id='$SPEC_ID' AND user_id='$AIRL_USER';"
    fi

    FIXPOINT_OK=$(db_exec "$DB" "SELECT fixpoint_verified FROM approval_specs WHERE spec_id='$SPEC_ID' AND user_id='$AIRL_USER';")
    if [[ "$FIXPOINT_OK" != "1" ]]; then
        # Also check fixpoint_checks table directly
        FIXPOINT_LOGGED=$(db_exec "$DB" "SELECT COUNT(*) FROM fixpoint_checks WHERE project='AIRL' AND issue_ref='$ISSUE_REF' AND stage3_pass=1;")
        if [[ "$FIXPOINT_LOGGED" == "0" ]]; then
            echo ""
            echo "╔══════════════════════════════════════════════════════════════╗"
            echo "║  MERGE BLOCKED: AIRL fixpoint verification not complete      ║"
            echo "╠══════════════════════════════════════════════════════════════╣"
            echo "║  The three-stage build + fixpoint smoke test MUST pass       ║"
            echo "║  before any AIRL change can merge to main.                   ║"
            echo "║                                                              ║"
            echo "║  Run:                                                        ║"
            echo "║    cd ~/repos/AIRL                                           ║"
            echo "║    bash /mnt/b6d8b397-9fc1-42ac-a0da-8664a73d4ee9/airl-workflow/scripts/fixpoint-verify.sh $ISSUE_REF"
            echo "║                                                              ║"
            echo "║  Then retry: bash scripts/merge.sh $SPEC_ID              ║"
            echo "╚══════════════════════════════════════════════════════════════╝"
            echo ""
            exit 1
        fi
        # Fixpoint passed (logged in fixpoint_checks but spec not updated) — sync it now
        db_exec "$DB" "UPDATE approval_specs SET fixpoint_verified=1, g3_verified=1 WHERE spec_id='$SPEC_ID' AND user_id='$AIRL_USER';"
    fi
    echo "✓ AIRL fixpoint verified — cleared to merge"
fi
# ── END FIXPOINT GATE ────────────────────────────────────────────────────────

# Expand repo path
REPO_EXPANDED="${REPO/#\~/$HOME}"

# Handle empty worktree field (batch submission where sibling already merged)
if [[ -z "$WORKTREE" ]]; then
    SIBLING_MERGED=$(db_exec "$DB" "SELECT COUNT(*) FROM approval_specs WHERE project='$PROJECT' AND worker_id='$WORKER_ID' AND merge_status='merged' AND spec_id!='$SPEC_ID' AND user_id='$AIRL_USER' AND updated_at > datetime('now', '-1 hour');")
    if [[ "$SIBLING_MERGED" -gt 0 ]]; then
        echo "Empty worktree but sibling spec already merged — marking as merged"
        db_exec "$DB" "$(cat <<SQL
BEGIN;
UPDATE approval_specs SET merge_status='merged' WHERE spec_id='$SPEC_ID' AND user_id='$AIRL_USER';
UPDATE issue_queue SET status='completed', updated_at=datetime('now') WHERE issue_ref='$ISSUE_REF' AND creator_id='$AIRL_USER';
UPDATE agents SET status='idle', updated_at=datetime('now') WHERE identity='$WORKER_ID' AND user_id='$AIRL_USER';
COMMIT;
SQL
)"
        bash "$SCRIPT_DIR/audit-log.sh" "merger:workflow:01" "merge" "$SPEC_ID" "Batch merge $ISSUE_REF ($PROJECT) — sibling already merged"
        exit 0
    fi
    echo "Error: Worktree field is empty and no sibling spec has merged."
    db_exec "$DB" "UPDATE approval_specs SET merge_status='failed' WHERE spec_id='$SPEC_ID';"
    exit 1
fi

# Verify worktree exists on disk
WORKTREE_PATH="$REPO_EXPANDED/.worktrees/$WORKTREE"
if [[ ! -d "$WORKTREE_PATH" ]]; then
    # Check if changes already landed on main
    ALREADY_MERGED=$(git -C "$REPO_EXPANDED" log --oneline -200 main | grep -cF "$ISSUE_REF" || true)
    if [[ "$ALREADY_MERGED" -gt 0 ]]; then
        echo "Worktree gone but commits found on main — marking as merged"
        db_exec "$DB" "$(cat <<SQL
BEGIN;
UPDATE approval_specs SET merge_status='merged' WHERE spec_id='$SPEC_ID' AND user_id='$AIRL_USER';
UPDATE issue_queue SET status='completed', updated_at=datetime('now') WHERE issue_ref='$ISSUE_REF' AND creator_id='$AIRL_USER';
UPDATE agents SET status='idle', updated_at=datetime('now') WHERE identity='$WORKER_ID' AND user_id='$AIRL_USER';
COMMIT;
SQL
)"
        bash "$SCRIPT_DIR/audit-log.sh" "merger:workflow:01" "merge" "$SPEC_ID" "Already merged $ISSUE_REF ($PROJECT) — worktree gone"
        exit 0
    fi
    echo "Error: Worktree directory not found at $WORKTREE_PATH"
    echo "Reporting failure to Supervisor."
    db_exec "$DB" "UPDATE approval_specs SET merge_status='failed' WHERE spec_id='$SPEC_ID';"
    exit 1
fi

echo "=== Merge: $SPEC_ID ==="
echo "Project:  $PROJECT"
echo "Issue:    $ISSUE_REF"
echo "Worker:   $WORKER_ID"
echo "Worktree: $WORKTREE_PATH"
echo ""

# ── EXECUTE MERGE ───────────────────────────────────────────────────────────
# Squash-merge the worktree branch, commit, test, and clean up.
# DB state is updated AFTER a successful merge — not before.
SUMMARY=$(db_exec "$DB" "SELECT summary FROM approval_specs WHERE spec_id='$SPEC_ID';")
WORKTREE_BRANCH=$(git -C "$WORKTREE_PATH" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "")

echo "Squash-merging $WORKTREE into $REPO_EXPANDED..."
if ! git -C "$REPO_EXPANDED" merge --squash "$WORKTREE_BRANCH" 2>&1; then
    echo "Error: Squash merge failed — likely a conflict."
    echo "Rolling back..."
    git -C "$REPO_EXPANDED" reset --hard HEAD 2>/dev/null || true
    db_exec "$DB" "UPDATE approval_specs SET merge_status='failed' WHERE spec_id='$SPEC_ID' AND user_id='$AIRL_USER';"
    bash "$SCRIPT_DIR/audit-log.sh" "merger:workflow:01" "merge-failed" "$SPEC_ID" "Squash merge conflict for $ISSUE_REF ($PROJECT)"
    exit 1
fi

# Commit the squash merge
COMMIT_MSG="$(echo "$SUMMARY" | head -1) — Resolves $ISSUE_REF"
if ! git -C "$REPO_EXPANDED" commit -m "$COMMIT_MSG" 2>&1; then
    echo "Error: Commit failed (possibly nothing to commit)."
    git -C "$REPO_EXPANDED" reset --hard HEAD 2>/dev/null || true
    db_exec "$DB" "UPDATE approval_specs SET merge_status='failed' WHERE spec_id='$SPEC_ID' AND user_id='$AIRL_USER';"
    bash "$SCRIPT_DIR/audit-log.sh" "merger:workflow:01" "merge-failed" "$SPEC_ID" "Commit failed for $ISSUE_REF ($PROJECT)"
    exit 1
fi

MERGE_SHA=$(git -C "$REPO_EXPANDED" rev-parse --short HEAD)
echo "Committed: $MERGE_SHA"

# Run project-specific test suite
echo "Running test suite for $PROJECT..."
TEST_PASSED=true
case "$PROJECT" in
    AIRL)
        if ! (cd "$REPO_EXPANDED" && cargo test 2>&1); then
            TEST_PASSED=false
        fi
        ;;
    AIRLOS)
        if ! make -C "$REPO_EXPANDED" test 2>&1; then
            TEST_PASSED=false
        fi
        ;;
    *)
        # g3-compiled projects: run g3 test if a test file exists
        if [[ -f "$REPO_EXPANDED/test.airl" ]]; then
            if ! "$HOME/repos/AIRL/g3" -- "$REPO_EXPANDED/test.airl" 2>&1; then
                TEST_PASSED=false
            fi
        fi
        ;;
esac

if [[ "$TEST_PASSED" != "true" ]]; then
    echo "Error: Test suite failed after merge. Rolling back..."
    git -C "$REPO_EXPANDED" reset --hard HEAD~1
    db_exec "$DB" "UPDATE approval_specs SET merge_status='failed' WHERE spec_id='$SPEC_ID' AND user_id='$AIRL_USER';"
    bash "$SCRIPT_DIR/audit-log.sh" "merger:workflow:01" "merge-failed" "$SPEC_ID" "Tests failed after merge for $ISSUE_REF ($PROJECT)"
    exit 1
fi
echo "Tests passed."

# ── UPDATE DB STATE (after successful merge + tests) ────────────────────────
db_exec "$DB" "$(cat <<SQL
BEGIN;
UPDATE approval_specs SET merge_status='merged' WHERE spec_id='$SPEC_ID' AND user_id='$AIRL_USER';
UPDATE worktrees SET status='merged', updated_at=datetime('now') WHERE name='$WORKTREE' AND user_id='$AIRL_USER';
UPDATE issue_queue SET status='completed', updated_at=datetime('now') WHERE issue_ref='$ISSUE_REF' AND creator_id='$AIRL_USER';
UPDATE agents SET status='idle', updated_at=datetime('now') WHERE identity='$WORKER_ID' AND user_id='$AIRL_USER';
COMMIT;
SQL
)"

# Read bump_type from the approval spec artifact
ARTIFACT_PATH=$(db_exec "$DB" "SELECT artifact_path FROM approval_specs WHERE spec_id='$SPEC_ID';")
BUMP_TYPE=""
if [[ -n "$ARTIFACT_PATH" && -f "$ARTIFACT_PATH" ]]; then
    BUMP_TYPE=$(grep '| bump_type' "$ARTIFACT_PATH" | awk -F'|' '{print $3}' | xargs)
fi

bash "$SCRIPT_DIR/audit-log.sh" "merger:workflow:01" "merge" "$SPEC_ID" "Merged $ISSUE_REF ($PROJECT) from $WORKTREE [$MERGE_SHA]"

# Slack notification
if [[ -n "${SLACK_NOTIFY_ENABLED:-}" ]]; then
    source "$SCRIPT_DIR/lib/slack-notify.sh" 2>/dev/null || true
    slack_notify "merge" \
        "{\"spec_id\":\"$SPEC_ID\",\"project\":\"$PROJECT\",\"issue_ref\":\"$ISSUE_REF\",\"worker_id\":\"$WORKER_ID\",\"sha\":\"$MERGE_SHA\"}"
fi

# Bump project version
if [[ -n "$BUMP_TYPE" ]]; then
    bash "$SCRIPT_DIR/version-bump.sh" "$PROJECT" "$BUMP_TYPE" "$SPEC_ID" "$ISSUE_REF"
fi

# Regenerate api-manifest.json if this was an AIRL merge
if [[ "$PROJECT" == "AIRL" ]]; then
    bash "$SCRIPT_DIR/update-api-manifest.sh" || true  # non-fatal
fi

# Clean up worktree and branch
git -C "$REPO_EXPANDED" worktree remove "$WORKTREE_PATH" 2>/dev/null || echo "Warning: worktree remove failed — may need manual cleanup"
if [[ -n "$WORKTREE_BRANCH" && "$WORKTREE_BRANCH" != "main" && "$WORKTREE_BRANCH" != "master" ]]; then
    git -C "$REPO_EXPANDED" branch -d "$WORKTREE_BRANCH" 2>/dev/null || true
fi

# Run cascade rebuild for downstream dependents
bash "$SCRIPT_DIR/cascade.sh" "$PROJECT" 2>&1 || echo "Warning: cascade rebuild had failures — check downstream projects"

echo ""
echo "=== Merge Complete ==="
echo "  Spec:     $SPEC_ID"
echo "  Issue:    $ISSUE_REF → completed"
echo "  Commit:   $MERGE_SHA"
echo "  Worker:   $WORKER_ID → idle"
echo "  Worktree: removed"
