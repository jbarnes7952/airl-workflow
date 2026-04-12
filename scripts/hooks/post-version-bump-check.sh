#!/usr/bin/env bash
# Claude Code PostToolUse hook: verify AIRL release tag was pushed after version-bump.sh.
#
# This is a canary, not a gate. It warns if the tag is missing from origin
# so the Director can push manually before the session ends.
#
# Receives tool input+output JSON on stdin.
# Exit 0 always (warnings only — never block).

set -euo pipefail

INPUT="$(cat)"
COMMAND="$(echo "$INPUT" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('tool_input',{}).get('command',''))" 2>/dev/null || echo "")"

# Only check version-bump.sh calls for AIRL
if ! echo "$COMMAND" | grep -q "version-bump\.sh"; then
    exit 0
fi
if ! echo "$COMMAND" | grep -q "AIRL"; then
    exit 0
fi

# Extract the version from the VERSION file
AIRL_REPO="$HOME/repos/AIRL"
VERSION="$(cat "$AIRL_REPO/VERSION" 2>/dev/null || echo "")"
if [[ -z "$VERSION" ]]; then
    exit 0
fi

TAG="v${VERSION}"

# Check if tag exists on origin
if git -C "$AIRL_REPO" ls-remote --tags origin "$TAG" 2>/dev/null | grep -q "$TAG"; then
    echo "[release-check] $TAG is on origin ✓"
else
    echo ""
    echo "⚠️  RELEASE TAG MISSING: $TAG was not pushed to origin."
    echo "   GitHub release.yml will NOT fire until this is pushed."
    echo "   Run: cd $AIRL_REPO && git tag $TAG && git push origin $TAG"
    echo ""
fi

exit 0
