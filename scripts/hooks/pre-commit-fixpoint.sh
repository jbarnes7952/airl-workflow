#!/usr/bin/env bash
# Claude Code PreToolUse hook: block git commit on AIRL main unless fixpoint is verified.
#
# This closes the gap where Directors bypass merge.sh by running
# git merge --squash + git commit directly on the AIRL repo.
#
# Receives tool input JSON on stdin.
# Exit 0 = allow. Exit 2 = block with message shown to Claude.

set -euo pipefail

WORKFLOW_ROOT="/mnt/b6d8b397-9fc1-42ac-a0da-8664a73d4ee9/airl-workflow"
DB="$WORKFLOW_ROOT/db/workflow.db"
AIRL_REPO="$HOME/repos/AIRL"

# Read the command from stdin (Claude Code hook protocol)
INPUT="$(cat)"
COMMAND="$(echo "$INPUT" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('command',''))" 2>/dev/null || echo "")"

# Only gate git commit commands
if ! echo "$COMMAND" | grep -qE 'git\s+commit'; then
    exit 0
fi

# Determine if this commit targets the AIRL repo.
# Check for: cd ~/repos/AIRL, cd $HOME/repos/AIRL, git -C .../AIRL, or CWD is AIRL
TARGETS_AIRL=0
if echo "$COMMAND" | grep -qE 'cd\s+(~/repos/AIRL|(\$HOME|/home/[^/]+)/repos/AIRL|/mnt/[^/]+/AIRL)\b'; then
    TARGETS_AIRL=1
elif echo "$COMMAND" | grep -qE 'git\s+-C\s+[^\s]*AIRL\b'; then
    TARGETS_AIRL=1
elif [[ "$(realpath "$PWD" 2>/dev/null)" == "$(realpath "$AIRL_REPO" 2>/dev/null)" ]]; then
    TARGETS_AIRL=1
fi

if [[ "$TARGETS_AIRL" -eq 0 ]]; then
    exit 0
fi

# Check if we're on the main branch.
# For chained commands (cd ~/repos/AIRL && git commit), check the AIRL repo directly.
BRANCH="$(git -C "$AIRL_REPO" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "")"
if [[ "$BRANCH" != "main" && "$BRANCH" != "master" ]]; then
    exit 0  # Not on main — worker branch commits are fine
fi

# Check for a recent passing fixpoint (within last 2 hours)
RECENT_PASS="$(sqlite3 "$DB" ".timeout 5000" \
    "SELECT COUNT(*) FROM fixpoint_checks
     WHERE project='AIRL' AND stage3_pass=1
       AND checked_at >= datetime('now', '-2 hours');" 2>/dev/null || echo "0")"

if [[ "$RECENT_PASS" -gt 0 ]]; then
    exit 0  # Fixpoint verified recently — allow commit
fi

# BLOCK — no recent fixpoint verification
cat <<'BLOCK'
COMMIT BLOCKED by pre-commit-fixpoint hook.

You are committing to AIRL main, but no fixpoint verification has passed
in the last 2 hours. AIRL is a self-hosted compiler — every change to main
must be validated by the three-stage build + fixpoint smoke test.

Run this first:
  bash scripts/fixpoint-verify.sh <issue-ref>

The fixpoint test:
  Stage 1: cargo build --release --features aot
  Stage 2: build-g3.sh compiles bootstrap/*.airl
  Stage 3: new g3 compiles fixpoint_smoke.airl → output must equal 'sum:55|rev:cba'

Only after that passes will git commit on AIRL main be unblocked.
BLOCK
exit 2
