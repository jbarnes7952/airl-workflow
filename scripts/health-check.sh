#!/usr/bin/env bash
# Health check: reconcile DB state vs disk for all users
# Usage: health-check.sh
#
# - Marks worktrees with non-terminal status whose directory is missing as 'abandoned'
# - Reports issues in queued/assigned status with no active worktree
# - Exits 0 if nothing needs attention, 1 if any items need attention
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

if [[ ! -f "$DB" ]]; then
    echo "Error: Database not found at $DB. Run init-db.sh first."
    exit 1
fi

FIXED=0
NEEDS_ATTENTION=0
OK=0

# Check worktrees: non-terminal status but missing on disk
while IFS='|' read -r name repo status user; do
    REPO_EXPANDED="${repo/#\~/$HOME}"
    WORKTREE_PATH="$REPO_EXPANDED/.worktrees/$name"
    if [[ ! -d "$WORKTREE_PATH" ]]; then
        echo "FIXED: worktree '$name' ($user) marked $status but not on disk → abandoned"
        sqlite3 "$DB" "UPDATE worktrees SET status='abandoned', updated_at=datetime('now') WHERE name='$name';"
        FIXED=$((FIXED + 1))
    else
        OK=$((OK + 1))
    fi
done < <(sqlite3 "$DB" "SELECT name, repo, status, user_id FROM worktrees WHERE status IN ('active','submitted');")

# Check orphaned issues: queued/assigned but no active/submitted worktree
while IFS='|' read -r issue_ref project user issue_status; do
    HAS_WORKTREE=$(sqlite3 "$DB" "SELECT COUNT(*) FROM worktrees WHERE issue_ref='$issue_ref' AND status IN ('active','submitted');")
    if [[ "$HAS_WORKTREE" == "0" ]]; then
        echo "NEEDS ATTENTION: issue '$issue_ref' ($project, $user) is $issue_status but has no active worktree"
        NEEDS_ATTENTION=$((NEEDS_ATTENTION + 1))
    fi
done < <(sqlite3 "$DB" "SELECT issue_ref, project, user_id, status FROM issue_queue WHERE status IN ('queued','assigned');")

# Check agents: active but their issue is terminal or their worktree is gone
while IFS='|' read -r identity user_id agent_arch agent_host; do
    if [[ -n "$agent_arch" && "$agent_arch" != "$AIRL_ARCH" ]]; then
        echo "SKIP: $identity belongs to arch $agent_arch (ours: $AIRL_ARCH) — not touching"
        continue
    fi
    if [[ -n "$agent_host" && "$agent_host" != "$AIRL_HOST" ]]; then
        echo "SKIP: $identity belongs to host $agent_host (ours: $AIRL_HOST) — not touching"
        continue
    fi
    # Find the issue assigned to this worker
    ISSUE=$(sqlite3 "$DB" "SELECT issue_ref FROM issue_queue WHERE assigned_to='$identity' AND status NOT IN ('completed','cancelled') LIMIT 1;")
    if [[ -z "$ISSUE" ]]; then
        echo "FIXED: agent '$identity' ($user_id) is active but has no open issue → idle"
        sqlite3 "$DB" "UPDATE agents SET status='idle', updated_at=datetime('now') WHERE identity='$identity';"
        FIXED=$((FIXED+1))
    else
        # Check if the worktree exists
        WORKTREE_NAME=$(sqlite3 "$DB" "SELECT name FROM worktrees WHERE issue_ref='$ISSUE' AND status IN ('active','submitted') LIMIT 1;")
        if [[ -n "$WORKTREE_NAME" ]]; then
            REPO=$(sqlite3 "$DB" "SELECT repo FROM worktrees WHERE name='$WORKTREE_NAME' LIMIT 1;")
            REPO_EXPANDED="${REPO/#\~/$HOME}"
            if [[ ! -d "$REPO_EXPANDED/.worktrees/$WORKTREE_NAME" ]]; then
                echo "FIXED: agent '$identity' ($user_id) active but worktree missing on disk → idle"
                sqlite3 "$DB" "UPDATE agents SET status='idle', updated_at=datetime('now') WHERE identity='$identity';"
                FIXED=$((FIXED+1))
            else
                OK=$((OK+1))
            fi
        else
            echo "FIXED: agent '$identity' ($user_id) active but no active worktree → idle"
            sqlite3 "$DB" "UPDATE agents SET status='idle', updated_at=datetime('now') WHERE identity='$identity';"
            FIXED=$((FIXED+1))
        fi
    fi
done < <(sqlite3 "$DB" "SELECT identity, user_id, arch, host FROM agents WHERE status='active';")

echo ""
echo "=== Health Check Summary ==="
echo "OK:               $OK"
echo "Fixed:            $FIXED"
echo "Needs attention:  $NEEDS_ATTENTION"

[ "$NEEDS_ATTENTION" -eq 0 ]
