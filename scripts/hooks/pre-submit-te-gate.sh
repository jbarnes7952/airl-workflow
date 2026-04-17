#!/usr/bin/env bash
# Claude Code PreToolUse hook: block submit.sh unless Test Enforcement has signed off.
#
# Fires before every Bash tool call. If the command invokes submit.sh, this hook
# checks the test_enforcement table for a 'passed' record for that worker+issue.
# Blocks with exit 2 if TE has not signed off.
#
# Receives tool input JSON on stdin: {"command": "..."}
# Exit 0 = allow. Exit 2 = block with message shown to Claude.

set -euo pipefail

DB="/mnt/b6d8b397-9fc1-42ac-a0da-8664a73d4ee9/airl-workflow/db/workflow.db"

INPUT="$(cat)"
COMMAND="$(echo "$INPUT" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('command',''))" 2>/dev/null || echo "")"

# Only gate submit.sh calls
if ! echo "$COMMAND" | grep -q "submit\.sh"; then
    exit 0
fi

# Skip if it's a help/usage call (no args after submit.sh)
if echo "$COMMAND" | grep -qP "submit\.sh\s*$"; then
    exit 0
fi

# Extract worker-id (first positional arg) and issue-ref (second positional arg)
# Command form: bash scripts/submit.sh <worker-id> <issue-ref> <summary> <results> <bump>
# Use awk to parse args after submit.sh
ARGS="$(echo "$COMMAND" | sed 's/.*submit\.sh//' | xargs)"
WORKER_ID="$(echo "$ARGS" | awk '{print $1}')"
ISSUE_REF="$(echo "$ARGS"  | awk '{print $2}')"

if [[ -z "$WORKER_ID" || -z "$ISSUE_REF" ]]; then
    # Can't parse args — let submit.sh validate itself
    exit 0
fi

# Determine AIRL_USER
AIRL_USER="${AIRL_USER:-$(whoami)}"

# Query TE status
TE_STATUS="$(sqlite3 "$DB" "SELECT status FROM test_enforcement WHERE worker_id='$WORKER_ID' AND issue_ref='$ISSUE_REF' AND user_id='$AIRL_USER' LIMIT 1;" 2>/dev/null || echo "")"

if [[ "$TE_STATUS" == "passed" ]]; then
    exit 0  # TE signed off — allow submit
fi

# BLOCK
if [[ -z "$TE_STATUS" ]]; then
    STATUS_MSG="no TE record found — Test Enforcer has not run yet"
else
    TE_ROUND="$(sqlite3 "$DB" "SELECT round FROM test_enforcement WHERE worker_id='$WORKER_ID' AND issue_ref='$ISSUE_REF' AND user_id='$AIRL_USER' LIMIT 1;" 2>/dev/null || echo "?")"
    STATUS_MSG="status='$TE_STATUS' (round $TE_ROUND)"
fi

cat <<EOF
SUBMIT BLOCKED by pre-submit-te-gate hook.

Test Enforcement has not signed off for:
  Worker:    $WORKER_ID
  Issue:     $ISSUE_REF
  TE status: $STATUS_MSG

The Supervisor must spawn a Test Enforcer agent before calling submit.sh:

  1. Spawn: Agent(name="te-{project}-$ISSUE_REF", model="sonnet", ...)
     → hook auto-registers the TE agent in the DB
  2. TE writes missing tests, runs suite, then calls:
     - bash scripts/te-signoff.sh  (if tests pass)
     - bash scripts/te-reject.sh   (if tests fail — re-spawn Worker to fix)
  3. After te-signoff.sh: this gate will allow submit.sh to proceed.
EOF
exit 2
