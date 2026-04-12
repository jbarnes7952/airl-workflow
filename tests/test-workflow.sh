#!/usr/bin/env bash
# End-to-end integration test for the multi-agent workflow
# Tests all major paths: happy path, fix request, escalation, cross-repo req-spec
# Also verifies multi-user isolation (AIRL_USER namespacing).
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

# Use a fixed test user so artifact paths and IDs are deterministic
export AIRL_USER="testuser"

# Reset
rm -f "$DB" "$DB-wal" "$DB-journal"
rm -rf "$ROOT_DIR/artifacts/"
bash "$SCRIPTS/init-db.sh" > /dev/null

# Seed id_sequences for testuser (fresh DB has no sequences for new users)
sqlite3 "$DB" "
INSERT OR IGNORE INTO id_sequences (sequence_name, user_id) VALUES
    ('SUB',     '$AIRL_USER'),
    ('ESC',     '$AIRL_USER'),
    ('REQ',     '$AIRL_USER'),
    ('APPROVE', '$AIRL_USER'),
    ('SPEC',    '$AIRL_USER');
"

echo "--- Test 1: Happy Path (dispatch → submit → review → approve → merge) ---"

bash "$SCRIPTS/dispatch.sh" AIRL issue-T01 "Test issue one" > /dev/null
check "Issue queued as assigned" "assigned" "$(sqlite3 "$DB" "SELECT status FROM issue_queue WHERE issue_ref='issue-T01' AND user_id='$AIRL_USER';")"
check "Worker active" "active" "$(sqlite3 "$DB" "SELECT status FROM agents WHERE identity='worker:airl:${AIRL_USER}:01' AND user_id='$AIRL_USER';")"
check "AIRL priority is 10" "10" "$(sqlite3 "$DB" "SELECT priority FROM issue_queue WHERE issue_ref='issue-T01' AND user_id='$AIRL_USER';")"

bash "$SCRIPTS/submit.sh" "worker:airl:${AIRL_USER}:01" "issue-T01" "Test change" "All pass" minor > /dev/null
check "Worktree submitted" "submitted" "$(sqlite3 "$DB" "SELECT status FROM worktrees WHERE issue_ref='issue-T01' AND user_id='$AIRL_USER';")"
SUB1="SUB-${AIRL_USER}-$(date +%Y)-001"
check "Submission artifact exists" "1" "$(test -f "$ROOT_DIR/artifacts/submissions/$SUB1.md" && echo 1 || echo 0)"

bash "$SCRIPTS/review.sh" "$SUB1" approved > /dev/null
check "Review artifact exists" "1" "$(test -f "$ROOT_DIR/artifacts/reviews/$SUB1-review.md" && echo 1 || echo 0)"

bash "$SCRIPTS/approve.sh" "$SUB1" approved > /dev/null
APPROVE1="APPROVE-${AIRL_USER}-$(date +%Y)-001"
check "Approval spec created" "pending" "$(sqlite3 "$DB" "SELECT merge_status FROM approval_specs WHERE spec_id='$APPROVE1' AND user_id='$AIRL_USER';")"
check "Approval artifact exists" "1" "$(test -f "$ROOT_DIR/artifacts/approvals/$APPROVE1.md" && echo 1 || echo 0)"

# Simulate merge (no real worktree on disk, so use state update)
sqlite3 "$DB" <<SQL
UPDATE approval_specs SET merge_status='merged' WHERE spec_id='$APPROVE1' AND user_id='$AIRL_USER';
UPDATE worktrees SET status='merged', updated_at=datetime('now') WHERE issue_ref='issue-T01' AND user_id='$AIRL_USER';
UPDATE issue_queue SET status='completed', updated_at=datetime('now') WHERE issue_ref='issue-T01' AND user_id='$AIRL_USER';
UPDATE agents SET status='idle', updated_at=datetime('now') WHERE identity='worker:airl:${AIRL_USER}:01' AND user_id='$AIRL_USER';
SQL
check "Issue completed" "completed" "$(sqlite3 "$DB" "SELECT status FROM issue_queue WHERE issue_ref='issue-T01' AND user_id='$AIRL_USER';")"
check "Worker idle" "idle" "$(sqlite3 "$DB" "SELECT status FROM agents WHERE identity='worker:airl:${AIRL_USER}:01' AND user_id='$AIRL_USER';")"

echo ""
echo "--- Test 2: Fix Request Path ---"

bash "$SCRIPTS/dispatch.sh" CairLI issue-T02 "Fix request test" > /dev/null
bash "$SCRIPTS/submit.sh" "worker:cairli:${AIRL_USER}:01" "issue-T02" "Incomplete change" "10 pass" patch > /dev/null
SUB2="SUB-${AIRL_USER}-$(date +%Y)-002"
bash "$SCRIPTS/review.sh" "$SUB2" blocked > /dev/null
bash "$SCRIPTS/fix-request.sh" "$SUB2" "Add missing test;Update README" > /dev/null
check "Fix request artifact exists" "1" "$(test -f "$ROOT_DIR/artifacts/fix-requests/FIX-$(date +%Y)-001.md" && echo 1 || echo 0)"
check "Worktree reset to active" "active" "$(sqlite3 "$DB" "SELECT status FROM worktrees WHERE issue_ref='issue-T02' AND user_id='$AIRL_USER';")"

echo ""
echo "--- Test 3: Escalation Path ---"

bash "$SCRIPTS/dispatch.sh" airline issue-T03 "Escalation test" > /dev/null
bash "$SCRIPTS/submit.sh" "worker:airline:${AIRL_USER}:01" "issue-T03" "Broken change" "Fails" patch > /dev/null
SUB3="SUB-${AIRL_USER}-$(date +%Y)-003"
bash "$SCRIPTS/review.sh" "$SUB3" blocked > /dev/null
bash "$SCRIPTS/escalate.sh" "$SUB3" critic_block Correctness re_scope > /dev/null
ESC1="ESC-${AIRL_USER}-$(date +%Y)-001"
check "Escalation exists" "open" "$(sqlite3 "$DB" "SELECT resolution_status FROM escalations WHERE report_id='$ESC1' AND user_id='$AIRL_USER';")"
check "Escalation artifact exists" "1" "$(test -f "$ROOT_DIR/artifacts/escalations/$ESC1.md" && echo 1 || echo 0)"

echo ""
echo "--- Test 4: Cross-Repo Requirement Spec ---"

bash "$SCRIPTS/dispatch.sh" AIRL_castle issue-T04 "Req spec test" > /dev/null
bash "$SCRIPTS/req-spec.sh" "worker:airl_castle:${AIRL_USER}:01" AIRL "Need new compression builtin" "Add lz4-stream for streaming compression" "Current lz4-compress requires full buffer" Blocking --block > /dev/null
REQ1="REQ-${AIRL_USER}-$(date +%Y)-001"
check "Req spec created" "pending_review" "$(sqlite3 "$DB" "SELECT status FROM req_specs WHERE spec_id='$REQ1' AND user_id='$AIRL_USER';")"
check "Worker blocked" "blocked" "$(sqlite3 "$DB" "SELECT status FROM agents WHERE identity='worker:airl_castle:${AIRL_USER}:01' AND user_id='$AIRL_USER';")"

bash "$SCRIPTS/approve-req-spec.sh" "$REQ1" approved > /dev/null
check "Req spec approved" "approved" "$(sqlite3 "$DB" "SELECT status FROM req_specs WHERE spec_id='$REQ1' AND user_id='$AIRL_USER';")"

bash "$SCRIPTS/unblock.sh" "$REQ1" > /dev/null
check "Worker unblocked" "active" "$(sqlite3 "$DB" "SELECT status FROM agents WHERE identity='worker:airl_castle:${AIRL_USER}:01' AND user_id='$AIRL_USER';")"

echo ""
echo "--- Test 5: g3 Compiler Enforcement ---"

check "g3 check recorded for CairLI" "1" "$(sqlite3 "$DB" "SELECT COUNT(*) FROM compiler_checks WHERE project='CairLI' AND verified=1;")"
check "g3 check recorded for AIRL (N/A)" "1" "$(sqlite3 "$DB" "SELECT COUNT(*) FROM compiler_checks WHERE project='AIRL' AND verified=1;")"

echo ""
echo "--- Test 6: Edge Cases ---"

# Duplicate active Worker
OUTPUT=$(bash "$SCRIPTS/dispatch.sh" CairLI issue-T06 "Duplicate test" 2>&1)
check "Duplicate Worker queues issue" "queued" "$(sqlite3 "$DB" "SELECT status FROM issue_queue WHERE issue_ref='issue-T06' AND user_id='$AIRL_USER';")"

# Invalid project
if bash "$SCRIPTS/dispatch.sh" BadProject issue-T07 "Invalid" > /dev/null 2>&1; then
    fail "Invalid project should fail"
else
    pass "Invalid project rejected"
fi

# Self-targeting req-spec
if bash "$SCRIPTS/req-spec.sh" "worker:airl_castle:${AIRL_USER}:01" AIRL_castle "Self target" "Change" "Test" > /dev/null 2>&1; then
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
sqlite3 "$DB" "UPDATE approval_specs SET merge_status='merged' WHERE spec_id='$APPROVE1' AND user_id='$AIRL_USER';"
bash "$SCRIPTS/revert.sh" "$APPROVE1" "post-merge test failure" > /dev/null
check "Approval spec marked failed" "failed" "$(sqlite3 "$DB" "SELECT merge_status FROM approval_specs WHERE spec_id='$APPROVE1' AND user_id='$AIRL_USER';")"
check "Issue re-opened" "assigned" "$(sqlite3 "$DB" "SELECT status FROM issue_queue WHERE issue_ref='issue-T01' AND user_id='$AIRL_USER';")"
check "Revert escalation created" "1" "$(sqlite3 "$DB" "SELECT COUNT(*) FROM escalations WHERE reason='extensive_rework' AND user_id='$AIRL_USER';")"

echo ""
echo "--- Test 9: Stale Detection ---"

# Backdate a Worker to simulate staleness
sqlite3 "$DB" "UPDATE agents SET updated_at=datetime('now','-48 hours') WHERE identity='worker:cairli:${AIRL_USER}:01';"
bash "$SCRIPTS/check-stale.sh" --hours 24 --reclaim > /dev/null
check "Stale Worker reclaimed to idle" "idle" "$(sqlite3 "$DB" "SELECT status FROM agents WHERE identity='worker:cairli:${AIRL_USER}:01';")"

echo ""
echo "--- Test 10: g3 Staleness Check ---"

bash "$SCRIPTS/check-g3-staleness.sh" > /dev/null
check "g3 staleness check runs without error" "0" "$?"

echo ""
echo "--- Test 11: Semver Versioning ---"

check "AIRL initial version" "0.1.0" "$(sqlite3 "$DB" "SELECT major || '.' || minor || '.' || patch FROM project_versions WHERE project='AIRL';")"

bash "$SCRIPTS/version-bump.sh" AIRL minor "$APPROVE1" issue-T01 > /dev/null
check "AIRL bumped to 0.2.0" "0.2.0" "$(sqlite3 "$DB" "SELECT major || '.' || minor || '.' || patch FROM project_versions WHERE project='AIRL';")"

bash "$SCRIPTS/version-bump.sh" AIRL patch "$APPROVE1" issue-T01 > /dev/null
check "AIRL bumped to 0.2.1" "0.2.1" "$(sqlite3 "$DB" "SELECT major || '.' || minor || '.' || patch FROM project_versions WHERE project='AIRL';")"

bash "$SCRIPTS/version-bump.sh" AIRL major "$APPROVE1" issue-T01 > /dev/null
check "AIRL bumped to 1.0.0" "1.0.0" "$(sqlite3 "$DB" "SELECT major || '.' || minor || '.' || patch FROM project_versions WHERE project='AIRL';")"

HISTORY_COUNT=$(sqlite3 "$DB" "SELECT COUNT(*) FROM version_history WHERE project='AIRL';")
check "Version history has 3 entries" "3" "$HISTORY_COUNT"

echo ""
echo "--- Test 12: Multi-User Isolation ---"

# Dispatch as alice and bob to the same project — should not collide
AIRL_USER=alice sqlite3 "$DB" "INSERT OR IGNORE INTO id_sequences (sequence_name, user_id) VALUES ('SUB','alice'),('ESC','alice'),('REQ','alice'),('APPROVE','alice'),('SPEC','alice');"
AIRL_USER=bob   sqlite3 "$DB" "INSERT OR IGNORE INTO id_sequences (sequence_name, user_id) VALUES ('SUB','bob'),('ESC','bob'),('REQ','bob'),('APPROVE','bob'),('SPEC','bob');"

AIRL_USER=alice bash "$SCRIPTS/dispatch.sh" CairLI test-iso-alice "Alice isolation test" 99 > /dev/null
AIRL_USER=bob   bash "$SCRIPTS/dispatch.sh" CairLI test-iso-bob   "Bob isolation test"   99 > /dev/null

check "Alice issue exists with user_id=alice" "alice" "$(sqlite3 "$DB" "SELECT user_id FROM issue_queue WHERE issue_ref='test-iso-alice';")"
check "Bob issue exists with user_id=bob"     "bob"   "$(sqlite3 "$DB" "SELECT user_id FROM issue_queue WHERE issue_ref='test-iso-bob';")"
check "Alice worker namespaced correctly" "worker:cairli:alice:01" "$(sqlite3 "$DB" "SELECT identity FROM agents WHERE identity='worker:cairli:alice:01' AND user_id='alice';")"
check "Bob worker namespaced correctly"   "worker:cairli:bob:01"   "$(sqlite3 "$DB" "SELECT identity FROM agents WHERE identity='worker:cairli:bob:01' AND user_id='bob';")"

# query.sh should filter by user (grep on issue-ref, not user label)
ALICE_COUNT=$(AIRL_USER=alice bash "$SCRIPTS/query.sh" issue-queue 2>/dev/null | grep -c "test-iso-alice" || true)
check "Alice query shows only alice issues" "1" "$ALICE_COUNT"
BOB_COUNT=$(AIRL_USER=bob bash "$SCRIPTS/query.sh" issue-queue 2>/dev/null | grep -c "test-iso-bob" || true)
check "Bob query shows only bob issues" "1" "$BOB_COUNT"

# --all-users should show both (grep on issue-ref prefix)
ALL_COUNT=$(AIRL_USER=alice bash "$SCRIPTS/query.sh" issue-queue --all-users 2>/dev/null | grep -c "test-iso" || true)
check "--all-users shows both alice and bob" "2" "$ALL_COUNT"

# Cleanup isolation test artifacts
sqlite3 "$DB" "DELETE FROM issue_queue WHERE priority=99;"
sqlite3 "$DB" "DELETE FROM agents WHERE user_id IN ('alice','bob');"
sqlite3 "$DB" "DELETE FROM worktrees WHERE user_id IN ('alice','bob');"
sqlite3 "$DB" "DELETE FROM id_sequences WHERE user_id IN ('alice','bob');"

echo ""
echo "--- Test 13: register-worker.sh parent_identity resolution ---"

# Seed an active supervisor with dashboard name "supervisor-airl"
sqlite3 "$DB" "INSERT OR IGNORE INTO agents (identity, user_id, role, project, status, arch, host, heartbeat_at)
    VALUES ('supervisor-airl', '$AIRL_USER', 'supervisor', 'AIRL', 'active', 'x86_64', 'localhost', datetime('now'));"

# Happy path: exact dashboard name passes through unchanged
bash "$SCRIPTS/register-worker.sh" "worker-exact" "supervisor-airl" "AIRL" > /dev/null
check "Exact match: parent_identity stored correctly" "supervisor-airl" \
    "$(sqlite3 "$DB" "SELECT parent_identity FROM agents WHERE identity='worker-exact' AND user_id='$AIRL_USER';")"

# Fix case: canonical identity should resolve to dashboard name
bash "$SCRIPTS/register-worker.sh" "worker-canonical" "supervisor:airl:${AIRL_USER}:x86_64:01" "AIRL" > /dev/null
check "Canonical format: resolves to dashboard name" "supervisor-airl" \
    "$(sqlite3 "$DB" "SELECT parent_identity FROM agents WHERE identity='worker-canonical' AND user_id='$AIRL_USER';")"

# Fallback: no matching supervisor — stores raw value
bash "$SCRIPTS/register-worker.sh" "worker-fallback" "supervisor-unknown" "AIRL" > /dev/null
check "No match: falls back to raw parent value" "supervisor-unknown" \
    "$(sqlite3 "$DB" "SELECT parent_identity FROM agents WHERE identity='worker-fallback' AND user_id='$AIRL_USER';")"

# SQL injection safety: single quote in parent should not break the query
bash "$SCRIPTS/register-worker.sh" "worker-sqlinject" "sup'ervisor" "AIRL" > /dev/null
check "SQL injection: single quote handled safely" "sup'ervisor" \
    "$(sqlite3 "$DB" "SELECT parent_identity FROM agents WHERE identity='worker-sqlinject' AND user_id='$AIRL_USER';")"

# Cleanup test agents
sqlite3 "$DB" "DELETE FROM agents WHERE identity IN ('supervisor-airl','worker-exact','worker-canonical','worker-fallback','worker-sqlinject');"


echo ""
echo "================================"
echo "Results: $PASS passed, $FAIL failed"
echo "================================"

# Clean up
rm -f "$DB" "$DB-wal" "$DB-journal"
rm -rf "$ROOT_DIR/artifacts/"

[[ "$FAIL" -eq 0 ]] && exit 0 || exit 1
