#!/usr/bin/env bash
# End-to-end integration test for the multi-agent workflow
# Tests all major paths: happy path, fix request, escalation, cross-repo req-spec
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
SCRIPTS="$ROOT_DIR/scripts"
DB="$ROOT_DIR/db/workflow.db"

PASS=0
FAIL=0

pass() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }

check() {
    local desc="$1"
    local expected="$2"
    local actual="$3"
    if [[ "$actual" == "$expected" ]]; then
        pass "$desc"
    else
        fail "$desc (expected '$expected', got '$actual')"
    fi
}

echo "=== Multi-Agent Workflow Integration Tests ==="
echo ""

# Reset
rm -f "$DB" "$DB-wal" "$DB-journal"
rm -rf "$ROOT_DIR/artifacts/"
bash "$SCRIPTS/init-db.sh" > /dev/null

echo "--- Test 1: Happy Path (dispatch → submit → review → approve → merge) ---"

bash "$SCRIPTS/dispatch.sh" AIRL issue-T01 "Test issue one" > /dev/null
check "Issue queued as assigned" "assigned" "$(sqlite3 "$DB" "SELECT status FROM issue_queue WHERE issue_ref='issue-T01';")"
check "Worker active" "active" "$(sqlite3 "$DB" "SELECT status FROM agents WHERE identity='worker:airl:01';")"
check "AIRL priority is 10" "10" "$(sqlite3 "$DB" "SELECT priority FROM issue_queue WHERE issue_ref='issue-T01';")"

bash "$SCRIPTS/submit.sh" "worker:airl:01" "issue-T01" "Test change" "All pass" minor > /dev/null
check "Worktree submitted" "submitted" "$(sqlite3 "$DB" "SELECT status FROM worktrees WHERE issue_ref='issue-T01';")"
check "Submission artifact exists" "1" "$(test -f "$ROOT_DIR/artifacts/submissions/SUB-2026-001.md" && echo 1 || echo 0)"

bash "$SCRIPTS/review.sh" SUB-2026-001 approved > /dev/null
check "Review artifact exists" "1" "$(test -f "$ROOT_DIR/artifacts/reviews/SUB-2026-001-review.md" && echo 1 || echo 0)"

bash "$SCRIPTS/approve.sh" SUB-2026-001 approved > /dev/null
check "Approval spec created" "pending" "$(sqlite3 "$DB" "SELECT merge_status FROM approval_specs WHERE spec_id='APPROVE-2026-001';")"
check "Approval artifact exists" "1" "$(test -f "$ROOT_DIR/artifacts/approvals/APPROVE-2026-001.md" && echo 1 || echo 0)"

# Simulate merge (no real worktree on disk, so use state update)
sqlite3 "$DB" <<SQL
UPDATE approval_specs SET merge_status='merged' WHERE spec_id='APPROVE-2026-001';
UPDATE worktrees SET status='merged', updated_at=datetime('now') WHERE issue_ref='issue-T01';
UPDATE issue_queue SET status='completed', updated_at=datetime('now') WHERE issue_ref='issue-T01';
UPDATE agents SET status='idle', updated_at=datetime('now') WHERE identity='worker:airl:01';
SQL
check "Issue completed" "completed" "$(sqlite3 "$DB" "SELECT status FROM issue_queue WHERE issue_ref='issue-T01';")"
check "Worker idle" "idle" "$(sqlite3 "$DB" "SELECT status FROM agents WHERE identity='worker:airl:01';")"

echo ""
echo "--- Test 2: Fix Request Path ---"

bash "$SCRIPTS/dispatch.sh" CairLI issue-T02 "Fix request test" > /dev/null
bash "$SCRIPTS/submit.sh" "worker:cairli:01" "issue-T02" "Incomplete change" "10 pass" patch > /dev/null
bash "$SCRIPTS/review.sh" SUB-2026-002 blocked > /dev/null
bash "$SCRIPTS/fix-request.sh" SUB-2026-002 "Add missing test;Update README" > /dev/null
check "Fix request artifact exists" "1" "$(test -f "$ROOT_DIR/artifacts/fix-requests/FIX-2026-001.md" && echo 1 || echo 0)"
check "Worktree reset to active" "active" "$(sqlite3 "$DB" "SELECT status FROM worktrees WHERE issue_ref='issue-T02';")"

echo ""
echo "--- Test 3: Escalation Path ---"

bash "$SCRIPTS/dispatch.sh" airline issue-T03 "Escalation test" > /dev/null
bash "$SCRIPTS/submit.sh" "worker:airline:01" "issue-T03" "Broken change" "Fails" patch > /dev/null
bash "$SCRIPTS/review.sh" SUB-2026-003 blocked > /dev/null
bash "$SCRIPTS/escalate.sh" SUB-2026-003 critic_block Correctness re_scope > /dev/null
check "Escalation exists" "open" "$(sqlite3 "$DB" "SELECT resolution_status FROM escalations WHERE report_id='ESC-2026-001';")"
check "Escalation artifact exists" "1" "$(test -f "$ROOT_DIR/artifacts/escalations/ESC-2026-001.md" && echo 1 || echo 0)"

echo ""
echo "--- Test 4: Cross-Repo Requirement Spec ---"

bash "$SCRIPTS/dispatch.sh" AIRL_castle issue-T04 "Req spec test" > /dev/null
bash "$SCRIPTS/req-spec.sh" "worker:airl_castle:01" AIRL "Need new compression builtin" "Add lz4-stream for streaming compression" "Current lz4-compress requires full buffer" Blocking --block > /dev/null
check "Req spec created" "pending_review" "$(sqlite3 "$DB" "SELECT status FROM req_specs WHERE spec_id='REQ-2026-001';")"
check "Worker blocked" "blocked" "$(sqlite3 "$DB" "SELECT status FROM agents WHERE identity='worker:airl_castle:01';")"

bash "$SCRIPTS/approve-req-spec.sh" REQ-2026-001 approved > /dev/null
check "Req spec approved" "approved" "$(sqlite3 "$DB" "SELECT status FROM req_specs WHERE spec_id='REQ-2026-001';")"

bash "$SCRIPTS/unblock.sh" REQ-2026-001 > /dev/null
check "Worker unblocked" "active" "$(sqlite3 "$DB" "SELECT status FROM agents WHERE identity='worker:airl_castle:01';")"

echo ""
echo "--- Test 5: g3 Compiler Enforcement ---"

check "g3 check recorded for CairLI" "1" "$(sqlite3 "$DB" "SELECT COUNT(*) FROM compiler_checks WHERE project='CairLI' AND verified=1;")"
check "g3 check recorded for AIRL (N/A)" "1" "$(sqlite3 "$DB" "SELECT COUNT(*) FROM compiler_checks WHERE project='AIRL' AND verified=1;")"

echo ""
echo "--- Test 6: Edge Cases ---"

# Duplicate active Worker
OUTPUT=$(bash "$SCRIPTS/dispatch.sh" CairLI issue-T06 "Duplicate test" 2>&1)
check "Duplicate Worker queues issue" "queued" "$(sqlite3 "$DB" "SELECT status FROM issue_queue WHERE issue_ref='issue-T06';")"

# Invalid project
if bash "$SCRIPTS/dispatch.sh" BadProject issue-T07 "Invalid" > /dev/null 2>&1; then
    fail "Invalid project should fail"
else
    pass "Invalid project rejected"
fi

# Self-targeting req-spec
if bash "$SCRIPTS/req-spec.sh" "worker:airl_castle:01" AIRL_castle "Self target" "Change" "Test" > /dev/null 2>&1; then
    fail "Self-targeting req-spec should fail"
else
    pass "Self-targeting req-spec rejected"
fi

echo ""
echo "--- Test 7: Audit Log ---"

AUDIT_COUNT=$(sqlite3 "$DB" "SELECT COUNT(*) FROM audit_log;")
check "Audit log has entries" "1" "$(( AUDIT_COUNT > 0 ? 1 : 0 ))"
check "Dispatch logged" "1" "$(sqlite3 "$DB" "SELECT COUNT(*) FROM audit_log WHERE action='dispatch' AND target='issue-T01';")"
check "Submit logged" "1" "$(sqlite3 "$DB" "SELECT COUNT(*) FROM audit_log WHERE action='submit' AND target='issue-T01';")"
check "Approve logged" "1" "$(sqlite3 "$DB" "SELECT COUNT(*) FROM audit_log WHERE action='approve';" | head -1)"

echo ""
echo "--- Test 8: Revert ---"

# Simulate a merged spec, then revert
sqlite3 "$DB" "UPDATE approval_specs SET merge_status='merged' WHERE spec_id='APPROVE-2026-001';"
bash "$SCRIPTS/revert.sh" APPROVE-2026-001 "post-merge test failure" > /dev/null
check "Approval spec marked failed" "failed" "$(sqlite3 "$DB" "SELECT merge_status FROM approval_specs WHERE spec_id='APPROVE-2026-001';")"
check "Issue re-opened" "assigned" "$(sqlite3 "$DB" "SELECT status FROM issue_queue WHERE issue_ref='issue-T01';")"
check "Revert escalation created" "1" "$(sqlite3 "$DB" "SELECT COUNT(*) FROM escalations WHERE reason='extensive_rework';")"

echo ""
echo "--- Test 9: Stale Detection ---"

# Backdate a Worker to simulate staleness
sqlite3 "$DB" "UPDATE agents SET updated_at=datetime('now','-48 hours') WHERE identity='worker:cairli:01';"
bash "$SCRIPTS/check-stale.sh" --hours 24 --reclaim > /dev/null
check "Stale Worker reclaimed to idle" "idle" "$(sqlite3 "$DB" "SELECT status FROM agents WHERE identity='worker:cairli:01';")"

echo ""
echo "--- Test 10: g3 Staleness Check ---"

bash "$SCRIPTS/check-g3-staleness.sh" > /dev/null
check "g3 staleness check runs without error" "0" "$?"

echo ""
echo "--- Test 11: Semver Versioning ---"

check "AIRL initial version" "0.1.0" "$(sqlite3 "$DB" "SELECT major || '.' || minor || '.' || patch FROM project_versions WHERE project='AIRL';")"

# The happy path merge (Test 1) should have bumped AIRL to 0.2.0 (minor)
# But we simulated the merge with raw SQL, so let's do a proper bump
bash "$SCRIPTS/version-bump.sh" AIRL minor APPROVE-2026-001 issue-T01 > /dev/null
check "AIRL bumped to 0.2.0" "0.2.0" "$(sqlite3 "$DB" "SELECT major || '.' || minor || '.' || patch FROM project_versions WHERE project='AIRL';")"

bash "$SCRIPTS/version-bump.sh" AIRL patch APPROVE-2026-001 issue-T01 > /dev/null
check "AIRL bumped to 0.2.1" "0.2.1" "$(sqlite3 "$DB" "SELECT major || '.' || minor || '.' || patch FROM project_versions WHERE project='AIRL';")"

bash "$SCRIPTS/version-bump.sh" AIRL major APPROVE-2026-001 issue-T01 > /dev/null
check "AIRL bumped to 1.0.0" "1.0.0" "$(sqlite3 "$DB" "SELECT major || '.' || minor || '.' || patch FROM project_versions WHERE project='AIRL';")"

HISTORY_COUNT=$(sqlite3 "$DB" "SELECT COUNT(*) FROM version_history WHERE project='AIRL';")
check "Version history has 3 entries" "3" "$HISTORY_COUNT"

echo ""
echo "================================"
echo "Results: $PASS passed, $FAIL failed"
echo "================================"

# Clean up
rm -f "$DB" "$DB-wal" "$DB-journal"
rm -rf "$ROOT_DIR/artifacts/"

[[ "$FAIL" -eq 0 ]] && exit 0 || exit 1
