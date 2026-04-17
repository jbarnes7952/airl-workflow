#!/usr/bin/env bash
# Claim an issue for direct work by a supervisor (or any agent).
# Usage: claim-issue.sh <issue-ref> <agent-identity> [worktree-name]
#
# Updates issue_queue to 'assigned' and optionally registers a worktree.
# Use this when a supervisor works an issue directly without dispatch.sh.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

if [[ $# -lt 2 ]]; then
    echo "Usage: claim-issue.sh <issue-ref> <agent-identity> [worktree-name]"
    echo "  issue-ref:      Issue identifier (e.g., SPEC-jbarnes-2026-005)"
    echo "  agent-identity: Agent claiming the issue (e.g., supervisor-airl)"
    echo "  worktree-name:  Optional worktree name to register"
    exit 1
fi

ISSUE_REF="$1"
AGENT_ID="$2"
WORKTREE_NAME="${3:-}"

# Verify the issue exists
ISSUE=$(db_exec "$DB" "SELECT id, project, status FROM issue_queue WHERE issue_ref='$ISSUE_REF';")
if [[ -z "$ISSUE" ]]; then
    echo "Error: Issue '$ISSUE_REF' not found in queue."
    exit 1
fi

PROJECT=$(echo "$ISSUE" | cut -d'|' -f2)
STATUS=$(echo "$ISSUE" | cut -d'|' -f3)

if [[ "$STATUS" == "assigned" ]]; then
    CURRENT=$(db_exec "$DB" "SELECT assigned_to FROM issue_queue WHERE issue_ref='$ISSUE_REF';")
    if [[ "$CURRENT" == "$AGENT_ID" ]]; then
        echo "Issue '$ISSUE_REF' already claimed by $AGENT_ID."
        exit 0
    fi
    echo "Error: Issue '$ISSUE_REF' already assigned to '$CURRENT'."
    exit 1
fi

if [[ "$STATUS" != "queued" ]]; then
    echo "Error: Issue '$ISSUE_REF' has status '$STATUS' — can only claim queued issues."
    exit 1
fi

# Claim the issue
db_exec "$DB" "
    BEGIN IMMEDIATE;
    UPDATE issue_queue SET status='assigned', assigned_to='$AGENT_ID', worker_user_id='$AIRL_USER', updated_at=datetime('now')
        WHERE issue_ref='$ISSUE_REF';
    COMMIT;"

echo "Claimed issue '$ISSUE_REF' ($PROJECT) → $AGENT_ID"

# Optionally register the worktree
if [[ -n "$WORKTREE_NAME" ]]; then
    REPO="~/repos/$PROJECT"
    db_exec "$DB" "
        INSERT OR IGNORE INTO worktrees (name, user_id, repo, issue_ref, worker_id)
            VALUES ('$WORKTREE_NAME', '$AIRL_USER', '$REPO', '$ISSUE_REF', '$AGENT_ID');"
    echo "Registered worktree: $WORKTREE_NAME"
fi

bash "$SCRIPT_DIR/audit-log.sh" "$AGENT_ID" "claim" "$ISSUE_REF" "Claimed by $AGENT_ID ($PROJECT)" 2>/dev/null || true
