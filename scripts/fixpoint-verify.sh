#!/usr/bin/env bash
# Run the full AIRL three-stage build + fixpoint test and record via ATC.
# MANDATORY before merging any AIRL change.
#
# Usage: fixpoint-verify.sh <issue-ref> [--agent <agent-id>]
# Exit 0 on pass. Exit 1 on failure.
set -euo pipefail

if [[ $# -lt 1 ]]; then
    echo "Usage: fixpoint-verify.sh <issue-ref> [--agent <agent-id>] [--worktree <path>]"
    exit 1
fi

ISSUE_REF="$1"; shift
AGENT_ID="${AIRL_USER:-unknown}"
EXPLICIT_WORKTREE=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --agent) AGENT_ID="$2"; shift 2 ;;
        --worktree) EXPLICIT_WORKTREE="$2"; shift 2 ;;
        *) echo "Unknown arg: $1"; exit 1 ;;
    esac
done

AIRL_REPO="$HOME/repos/AIRL"
[[ -d "$AIRL_REPO" ]] || { echo "ERROR: AIRL repo not found at $AIRL_REPO"; exit 1; }

# Resolve worktree path: explicit > CWD inside AIRL > main repo
if [[ -n "$EXPLICIT_WORKTREE" ]]; then
    AIRL_WORKTREE="$EXPLICIT_WORKTREE"
elif [[ "$PWD" == "$AIRL_REPO"* ]]; then
    AIRL_WORKTREE="$PWD"
else
    AIRL_WORKTREE="$AIRL_REPO"
fi

echo "=== AIRL Fixpoint Verification: $ISSUE_REF ==="
echo "Worktree: $AIRL_WORKTREE"
echo ""

# Stage 1: Rust → binary via cargo
echo "--- Stage 1: cargo build ---"
source "$HOME/.cargo/env" 2>/dev/null || true
BUILD_LOG="$(mktemp /tmp/g3-fixpoint-stage1-XXXXXX.log)"
(cd "$AIRL_WORKTREE" && cargo build --release --features aot) >"$BUILD_LOG" 2>&1 || {
    echo "STAGE 1 FAILED: cargo build --release --features aot"
    tail -40 "$BUILD_LOG"; rm -f "$BUILD_LOG"
    exit 1
}
echo "Stage 1 OK"; rm -f "$BUILD_LOG"

# Stage 2+3: build-g3.sh compiles bootstrap/*.airl and runs fixpoint smoke test
echo "--- Stage 2+3: build-g3.sh ---"
G3_LOG="$(mktemp /tmp/g3-fixpoint-stage23-XXXXXX.log)"
(cd "$AIRL_WORKTREE" && bash scripts/build-g3.sh) >"$G3_LOG" 2>&1 || {
    echo "STAGE 2/3 FAILED:"
    tail -40 "$G3_LOG"; rm -f "$G3_LOG"
    exit 1
}

if ! grep -q "Stage 3 OK" "$G3_LOG"; then
    echo "FIXPOINT FAILED: Stage 3 did not pass"
    tail -20 "$G3_LOG"; rm -f "$G3_LOG"
    exit 1
fi

STAGE3_LINE=$(grep "Stage 3 OK" "$G3_LOG" | head -1)
echo "Stage 2+3 OK: $STAGE3_LINE"
rm -f "$G3_LOG"

echo ""
echo "=== FIXPOINT VERIFIED: $ISSUE_REF cleared for merge ==="
