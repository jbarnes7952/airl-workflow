#!/usr/bin/env bash
# Run the full AIRL three-stage build + fixpoint test and record the result.
# This MUST be called (and pass) before merge.sh will accept an AIRL issue.
#
# Usage: fixpoint-verify.sh <issue-ref> [--agent <agent-id>]
#
# Exit 0 on pass (records fixpoint_verified=1 in DB and approval_specs).
# Exit 1 on failure (records result, prints diagnostics, does NOT update approval_specs).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

if [[ $# -lt 1 ]]; then
    echo "Usage: fixpoint-verify.sh <issue-ref> [--agent <agent-id>]"
    exit 1
fi

ISSUE_REF="$1"
shift
AGENT_ID="${AIRL_USER}"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --agent) AGENT_ID="$2"; shift 2 ;;
        *) echo "Unknown arg: $1"; exit 1 ;;
    esac
done

AIRL_REPO="$HOME/repos/AIRL"
if [[ ! -d "$AIRL_REPO" ]]; then
    echo "ERROR: AIRL repo not found at $AIRL_REPO"
    exit 1
fi

echo "=== AIRL Fixpoint Verification for $ISSUE_REF ==="
echo "This is mandatory before merging any AIRL change."
echo ""

# Stage 1: Rust → g3 binary via cargo
echo "--- Stage 1: cargo build ---"
source "$HOME/.cargo/env" 2>/dev/null || true
BUILD_LOG="/tmp/g3-fixpoint-stage1-$$.log"
(
    cd "$AIRL_REPO"
    cargo build --release --features aot
) > "$BUILD_LOG" 2>&1 || {
    echo "STAGE 1 FAILED: cargo build --release --features aot"
    tail -40 "$BUILD_LOG"
    sqlite3 "$DB" "INSERT INTO fixpoint_checks (project, issue_ref, g3_build, stage3_pass, output, checked_by) VALUES ('AIRL', '$ISSUE_REF', 'stage1-failed', 0, 'cargo build failed', '$AGENT_ID');"
    rm -f "$BUILD_LOG"
    exit 1
}
echo "Stage 1 OK"
rm -f "$BUILD_LOG"

# Stage 2+3: build-g3.sh compiles bootstrap/*.airl and runs fixpoint smoke test
echo "--- Stage 2+3: build-g3.sh (includes fixpoint smoke) ---"
G3_LOG="/tmp/g3-fixpoint-stage23-$$.log"
(
    cd "$AIRL_REPO"
    bash scripts/build-g3.sh
) > "$G3_LOG" 2>&1 || {
    echo "STAGE 2/3 FAILED:"
    tail -40 "$G3_LOG"
    # Capture relevant lines for DB
    FAIL_OUTPUT=$(tail -20 "$G3_LOG" | tr "'" '"')
    sqlite3 "$DB" "INSERT INTO fixpoint_checks (project, issue_ref, g3_build, stage3_pass, output, checked_by) VALUES ('AIRL', '$ISSUE_REF', 'build-failed', 0, '$FAIL_OUTPUT', '$AGENT_ID');"
    rm -f "$G3_LOG"
    exit 1
}

# Verify Stage 3 passed in the output
if ! grep -q "Stage 3 OK" "$G3_LOG"; then
    echo "FIXPOINT FAILED: Stage 3 did not pass (build may have succeeded but fixpoint smoke failed)"
    tail -20 "$G3_LOG"
    FAIL_OUTPUT=$(tail -20 "$G3_LOG" | tr "'" '"')
    sqlite3 "$DB" "INSERT INTO fixpoint_checks (project, issue_ref, g3_build, stage3_pass, output, checked_by) VALUES ('AIRL', '$ISSUE_REF', 'fixpoint-failed', 0, '$FAIL_OUTPUT', '$AGENT_ID');"
    rm -f "$G3_LOG"
    exit 1
fi

# Extract new g3 binary path from build output
G3_BUILD=$(grep "Done:.*builds/g3-" "$G3_LOG" | grep -oP 'builds/g3-[^\s]+' | head -1 || echo "unknown")
STAGE3_LINE=$(grep "Stage 3 OK" "$G3_LOG" | head -1)

echo "Stage 2+3 OK: $STAGE3_LINE"
rm -f "$G3_LOG"

# Record pass in fixpoint_checks
sqlite3 "$DB" "INSERT INTO fixpoint_checks (project, issue_ref, g3_build, stage3_pass, output, checked_by) VALUES ('AIRL', '$ISSUE_REF', '$G3_BUILD', 1, '$STAGE3_LINE', '$AGENT_ID');"

# Update approval_specs if one exists for this issue
SPEC_ID=$(sqlite3 "$DB" "SELECT spec_id FROM approval_specs WHERE issue_ref='$ISSUE_REF' AND user_id='$AIRL_USER' ORDER BY created_at DESC LIMIT 1;")
if [[ -n "$SPEC_ID" ]]; then
    sqlite3 "$DB" "UPDATE approval_specs SET fixpoint_verified=1, g3_verified=1 WHERE spec_id='$SPEC_ID' AND user_id='$AIRL_USER';"
    echo "Approval Spec $SPEC_ID: fixpoint_verified=1"
fi

bash "$SCRIPT_DIR/audit-log.sh" "$AGENT_ID" "fixpoint-verify" "$ISSUE_REF" "Fixpoint passed: $STAGE3_LINE (g3=$G3_BUILD)"

echo ""
echo "=== FIXPOINT VERIFIED: $ISSUE_REF is cleared for merge ==="
