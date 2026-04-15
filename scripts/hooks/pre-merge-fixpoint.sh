#!/usr/bin/env bash
# Claude Code PreToolUse hook: block Bash calls to merge.sh for AIRL
# unless fixpoint_verified=1 is recorded in the DB.
#
# Receives tool input JSON on stdin (CLAUDE_TOOL_INPUT env var may also be set).
# Exit 0 = allow. Exit 2 = block with message shown to Claude.

set -euo pipefail

DB="/mnt/b6d8b397-9fc1-42ac-a0da-8664a73d4ee9/airl-workflow/db/workflow.db"

# Read the command from stdin (Claude Code hook protocol)
INPUT="$(cat)"
COMMAND="$(echo "$INPUT" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('command',''))" 2>/dev/null || echo "")"

# Only gate merge.sh calls
if ! echo "$COMMAND" | grep -q "merge\.sh"; then
    exit 0
fi

# Extract approval spec ID — it's the first argument after merge.sh
SPEC_ID="$(echo "$COMMAND" | grep -oP 'merge\.sh\s+\K[^\s]+' | head -1 || echo "")"
if [[ -z "$SPEC_ID" || "$SPEC_ID" == "--failed" ]]; then
    exit 0
fi

# Check what project this spec is for
PROJECT="$(sqlite3 -cmd ".timeout 5000" "$DB" " SELECT project FROM approval_specs WHERE spec_id='$SPEC_ID' LIMIT 1;" 2>/dev/null || echo "")"
if [[ "$PROJECT" != "AIRL" ]]; then
    exit 0
fi

# Check fixpoint
ISSUE_REF="$(sqlite3 -cmd ".timeout 5000" "$DB" " SELECT issue_ref FROM approval_specs WHERE spec_id='$SPEC_ID' LIMIT 1;" 2>/dev/null || echo "")"
FIXPOINT_SPEC="$(sqlite3 -cmd ".timeout 5000" "$DB" " SELECT fixpoint_verified FROM approval_specs WHERE spec_id='$SPEC_ID' LIMIT 1;" 2>/dev/null || echo "0")"
FIXPOINT_LOG="$(sqlite3 -cmd ".timeout 5000" "$DB" " SELECT COUNT(*) FROM fixpoint_checks WHERE project='AIRL' AND issue_ref='$ISSUE_REF' AND stage3_pass=1;" 2>/dev/null || echo "0")"

if [[ "$FIXPOINT_SPEC" == "1" || "$FIXPOINT_LOG" -gt 0 ]]; then
    exit 0  # Verified — allow merge
fi

# BLOCK — fixpoint not verified
cat <<EOF
MERGE BLOCKED by fixpoint-gate hook.

Project AIRL requires the three-stage build + fixpoint smoke test to pass
before merge.sh can proceed. This has NOT been verified for $SPEC_ID ($ISSUE_REF).

Run this first:
  bash /mnt/b6d8b397-9fc1-42ac-a0da-8664a73d4ee9/airl-workflow/scripts/fixpoint-verify.sh $ISSUE_REF

The fixpoint test:
  Stage 1: cargo build --release --features aot
  Stage 2: build-g3.sh compiles bootstrap/*.airl
  Stage 3: new g3 compiles fixpoint_smoke.airl and output must equal 'sum:55|rev:cba'

Only after that passes will merge.sh be unblocked.
EOF
exit 2
