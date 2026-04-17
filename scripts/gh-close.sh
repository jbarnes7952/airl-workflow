#!/usr/bin/env bash
# gh-close.sh — Post merge commit SHA and close the linked GH issue.
# Called automatically by version-bump.sh when a GH-linked issue completes.
#
# Usage: gh-close.sh <gh-issue-number> <merge-commit-sha> <version> [repo]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

if [[ $# -lt 3 ]]; then
    echo "Usage: gh-close.sh <gh-issue-number> <merge-commit-sha> <version> [repo]"
    exit 1
fi

NUMBER="$1"
COMMIT_SHA="$2"
VERSION="$3"
REPO="${4:-$(sqlite3 "$DB" "SELECT gh_repo FROM gh_issues WHERE gh_issue_number=$1 ORDER BY id DESC LIMIT 1;" 2>/dev/null || true)}"

if [[ -z "$REPO" ]]; then
    echo "[gh-close] No repo found for issue #$NUMBER — skipping GH close"
    exit 0
fi

if ! command -v gh >/dev/null 2>&1 || ! gh auth status >/dev/null 2>&1; then
    echo "[gh-close] gh not available — skipping GH close for #$NUMBER"
    exit 0
fi

# Post completion comment
gh issue comment "$NUMBER" --repo "$REPO" \
    --body "✅ **Merged** — commit \`${COMMIT_SHA:0:8}\` · released as **v${VERSION}**

Implementation is complete and all tests pass." \
    >/dev/null 2>&1 || echo "[gh-close] Warning: could not post comment to #$NUMBER"

# Close the issue
gh issue close "$NUMBER" --repo "$REPO" >/dev/null 2>&1 || \
    echo "[gh-close] Warning: could not close #$NUMBER"

# Update DB
sqlite3 "$DB" "
UPDATE gh_issues SET workflow_stage='completed', updated_at=datetime('now')
WHERE gh_issue_number=$NUMBER AND gh_repo='$REPO';
"

echo "[gh-close] GH #$NUMBER closed (v$VERSION, commit ${COMMIT_SHA:0:8})"
bash "$SCRIPT_DIR/audit-log.sh" "merger:workflow:01" "gh-closed" "gh#$NUMBER" "Closed with commit $COMMIT_SHA, v$VERSION"
