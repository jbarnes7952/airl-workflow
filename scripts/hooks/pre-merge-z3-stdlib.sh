#!/usr/bin/env bash
# Claude Code PreToolUse hook: block merge.sh for AIRL issues that touch
# stdlib/*.airl unless Z3 contract verification passes on the worktree.
#
# This prevents shipping stdlib changes with unverified or disproven contracts.
# Complements pre-merge-fixpoint.sh (which gates on g3 fixpoint).
#
# Exit 0 = allow. Exit 2 = block with message shown to Claude.

set -euo pipefail

DB="/mnt/b6d8b397-9fc1-42ac-a0da-8664a73d4ee9/airl-workflow/db/workflow.db"
AIRL_REPO="$HOME/repos/AIRL"

# Read the command from stdin (Claude Code hook protocol)
INPUT="$(cat)"
COMMAND="$(echo "$INPUT" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('command',''))" 2>/dev/null || echo "")"

# Only gate merge.sh calls
if ! echo "$COMMAND" | grep -q "merge\.sh"; then
    exit 0
fi

# Extract approval spec ID
SPEC_ID="$(echo "$COMMAND" | grep -oP 'merge\.sh\s+\K[^\s]+' | head -1 || echo "")"
if [[ -z "$SPEC_ID" || "$SPEC_ID" == "--failed" ]]; then
    exit 0
fi

# Check what project this spec is for — only gate AIRL
PROJECT="$(sqlite3 -cmd ".timeout 5000" "$DB" \
    "SELECT project FROM approval_specs WHERE spec_id='$SPEC_ID' LIMIT 1;" 2>/dev/null || echo "")"
if [[ "$PROJECT" != "AIRL" ]]; then
    exit 0
fi

# Find the worktree for this issue
ISSUE_REF="$(sqlite3 -cmd ".timeout 5000" "$DB" \
    "SELECT issue_ref FROM approval_specs WHERE spec_id='$SPEC_ID' LIMIT 1;" 2>/dev/null || echo "")"
if [[ -z "$ISSUE_REF" ]]; then
    exit 0
fi

# Locate the worktree path
WT_NAME="$(sqlite3 -cmd ".timeout 5000" "$DB" \
    "SELECT name FROM worktrees WHERE issue_ref='$ISSUE_REF' AND repo LIKE '%AIRL%' AND status='submitted' LIMIT 1;" 2>/dev/null || echo "")"
if [[ -z "$WT_NAME" ]]; then
    exit 0  # No worktree found — let merge.sh handle it
fi

# Resolve worktree path
WT_PATH="$(cd "$AIRL_REPO" && git worktree list --porcelain 2>/dev/null \
    | grep -A1 "worktree.*$WT_NAME" | grep "^worktree " | sed 's/^worktree //' || echo "")"
if [[ -z "$WT_PATH" || ! -d "$WT_PATH" ]]; then
    exit 0  # Worktree not on disk — skip check
fi

# Check if this issue touches stdlib files
STDLIB_CHANGED="$(cd "$WT_PATH" && git diff --name-only main..HEAD -- stdlib/ 2>/dev/null | head -1 || echo "")"
if [[ -z "$STDLIB_CHANGED" ]]; then
    exit 0  # No stdlib changes — no Z3 gate needed
fi

# stdlib was changed — verify Z3 contracts
# Try to compile a minimal Z3 check using g3
G3="$AIRL_REPO/g3"
if [[ ! -x "$G3" ]]; then
    echo "BLOCKED: AIRL merge touches stdlib but g3 not found for Z3 verification." >&2
    echo "Build g3 first: cd ~/repos/AIRL && bash build-g3.sh" >&2
    exit 2
fi

# Run g3 on the changed stdlib files to trigger Z3 verification
# We compile a minimal program that imports the changed stdlib files
CHANGED_FILES="$(cd "$WT_PATH" && git diff --name-only main..HEAD -- stdlib/ 2>/dev/null)"
STDLIB_DIR="$WT_PATH/stdlib"

# Build a temp file that uses the changed stdlib modules
TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

cat > "$TMPDIR/z3-check.airl" <<'AIRL'
(defn z3-stdlib-check
  :sig [-> i64]
  :body 0)
(z3-stdlib-check)
AIRL

# Collect all stdlib files referenced by the changed ones
STDLIB_FILES=()
for f in $CHANGED_FILES; do
    FULL="$WT_PATH/$f"
    if [[ -f "$FULL" ]]; then
        STDLIB_FILES+=("$FULL")
    fi
done

if [[ ${#STDLIB_FILES[@]} -eq 0 ]]; then
    exit 0
fi

# Run g3 with Z3 verification on the changed stdlib files
Z3_OUTPUT="$("$G3" -- "${STDLIB_FILES[@]}" "$TMPDIR/z3-check.airl" -o "$TMPDIR/z3-check" 2>&1)" || {
    echo "BLOCKED: Z3 contract verification FAILED for stdlib changes in $ISSUE_REF." >&2
    echo "" >&2
    echo "Changed stdlib files:" >&2
    echo "$CHANGED_FILES" | sed 's/^/  /' >&2
    echo "" >&2
    # Extract just the Z3 error lines
    echo "$Z3_OUTPUT" | grep -E '(contract violation|counterexample|disproven)' | head -10 >&2
    echo "" >&2
    echo "Fix the contracts, then re-submit." >&2
    exit 2
}

# Check for Z3 warnings about disproven contracts in the output
if echo "$Z3_OUTPUT" | grep -qi "disproven\|contract violation"; then
    echo "BLOCKED: Z3 found disproven contracts in stdlib changes for $ISSUE_REF." >&2
    echo "$Z3_OUTPUT" | grep -iE '(disproven|contract violation|counterexample)' | head -10 >&2
    exit 2
fi

# Z3 verification passed
exit 0
