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
        db_exec "$DB" "UPDATE worktrees SET status='abandoned', updated_at=datetime('now') WHERE name='$name';"
        FIXED=$((FIXED + 1))
    else
        OK=$((OK + 1))
    fi
done < <(db_exec "$DB" "SELECT name, repo, status, user_id FROM worktrees WHERE status IN ('active','submitted');")

# Check orphaned issues: assigned but no active/submitted worktree → reset to queued
while IFS='|' read -r issue_ref project user issue_status; do
    HAS_WORKTREE=$(db_exec "$DB" "SELECT COUNT(*) FROM worktrees WHERE issue_ref='$issue_ref' AND status IN ('active','submitted');")
    if [[ "$HAS_WORKTREE" == "0" ]]; then
        if [[ "$issue_status" == "assigned" ]]; then
            echo "FIXED: issue '$issue_ref' ($project, $user) assigned but no active worktree → queued"
            db_exec "$DB" "UPDATE issue_queue SET status='queued', assigned_to=NULL, worker_user_id=NULL, updated_at=datetime('now') WHERE issue_ref='$issue_ref';"
            FIXED=$((FIXED + 1))
        fi
        # queued issues without a worktree are normal — no action needed
    fi
done < <(db_exec "$DB" "SELECT issue_ref, project, creator_id, status FROM issue_queue WHERE status IN ('queued','assigned');")

# Check agents: active but their issue is terminal or their worktree is gone
while IFS='|' read -r identity user_id agent_arch agent_host; do
    # Cross-arch agents: only skip if they still have an open issue on their arch.
    # If all their issues are terminal, it's safe to mark them idle regardless of arch.
    if [[ -n "$agent_arch" && "$agent_arch" != "$AIRL_ARCH" ]]; then
        OPEN=$(db_exec "$DB" "SELECT COUNT(*) FROM issue_queue WHERE assigned_to='$identity' AND status NOT IN ('completed','cancelled');")
        if [[ "$OPEN" -gt 0 ]]; then
            echo "SKIP: $identity belongs to arch $agent_arch (ours: $AIRL_ARCH) — still has open issue"
            continue
        fi
        echo "FIXED: agent '$identity' ($user_id, arch=$agent_arch) active but all issues terminal → idle"
        db_exec "$DB" "UPDATE agents SET status='idle', updated_at=datetime('now') WHERE identity='$identity';"
        FIXED=$((FIXED+1))
        continue
    fi
    if [[ -n "$agent_host" && "$agent_host" != "$AIRL_HOST" ]]; then
        echo "SKIP: $identity belongs to host $agent_host (ours: $AIRL_HOST) — not touching"
        continue
    fi
    # Directors and supervisors manage sessions, not issues — never auto-idle them
    ROLE=$(db_exec "$DB" "SELECT role FROM agents WHERE identity='$identity' LIMIT 1;")
    if [[ "$ROLE" == "director" || "$ROLE" == "supervisor" ]]; then
        echo "OK: $identity ($ROLE) — session agent, skipping issue check"
        OK=$((OK+1))
        continue
    fi
    # Find the issue assigned to this worker
    ISSUE=$(db_exec "$DB" "SELECT issue_ref FROM issue_queue WHERE assigned_to='$identity' AND status NOT IN ('completed','cancelled') LIMIT 1;")
    if [[ -z "$ISSUE" ]]; then
        echo "FIXED: agent '$identity' ($user_id) is active but has no open issue → idle"
        db_exec "$DB" "UPDATE agents SET status='idle', updated_at=datetime('now') WHERE identity='$identity';"
        FIXED=$((FIXED+1))
    else
        # Check if the worktree exists
        WORKTREE_NAME=$(db_exec "$DB" "SELECT name FROM worktrees WHERE issue_ref='$ISSUE' AND status IN ('active','submitted') LIMIT 1;")
        if [[ -n "$WORKTREE_NAME" ]]; then
            REPO=$(db_exec "$DB" "SELECT repo FROM worktrees WHERE name='$WORKTREE_NAME' LIMIT 1;")
            REPO_EXPANDED="${REPO/#\~/$HOME}"
            if [[ ! -d "$REPO_EXPANDED/.worktrees/$WORKTREE_NAME" ]]; then
                echo "FIXED: agent '$identity' ($user_id) active but worktree missing on disk → idle"
                db_exec "$DB" "UPDATE agents SET status='idle', updated_at=datetime('now') WHERE identity='$identity';"
                FIXED=$((FIXED+1))
            else
                OK=$((OK+1))
            fi
        else
            echo "FIXED: agent '$identity' ($user_id) active but no active worktree → idle"
            db_exec "$DB" "UPDATE agents SET status='idle', updated_at=datetime('now') WHERE identity='$identity';"
            FIXED=$((FIXED+1))
        fi
    fi
done < <(db_exec "$DB" "SELECT identity, user_id, arch, host FROM agents WHERE status='active';")

# Check supervisors: warn if active but no issue is assigned to them
while IFS='|' read -r identity user_id project; do
    HAS_ISSUE=$(db_exec "$DB" "SELECT COUNT(*) FROM issue_queue WHERE assigned_to='$identity' AND status='assigned';")
    if [[ "$HAS_ISSUE" == "0" ]]; then
        echo "WARN: supervisor '$identity' ($user_id, $project) is active but no issue is assigned to it"
        echo "  → Run: bash scripts/claim-issue.sh <issue-ref> $identity [worktree-name]"
        FIXED=$((FIXED+1))
    else
        OK=$((OK+1))
    fi
done < <(db_exec "$DB" "SELECT identity, user_id, project FROM agents WHERE role='supervisor' AND status='active';")

# Check directors: mark idle if heartbeat_at is stale (session died without cleanup)
# TTL = 300s (5 minutes) — heartbeat fires every 30s so 5 min means the session is gone
DIRECTOR_TTL=300
while IFS='|' read -r identity user_id; do
    AGE=$(db_exec "$DB" "
        SELECT CAST((julianday('now') - julianday(COALESCE(heartbeat_at, updated_at)))*86400 AS INTEGER)
        FROM agents WHERE identity='$identity' AND user_id='$user_id';")
    if [[ -z "$AGE" || "$AGE" -gt "$DIRECTOR_TTL" ]]; then
        echo "FIXED: director '$identity' ($user_id) heartbeat stale by ${AGE:-?}s → idle"
        db_exec "$DB" "UPDATE agents SET status='idle', updated_at=datetime('now')
                       WHERE identity='$identity' AND user_id='$user_id';"
        FIXED=$((FIXED+1))
    else
        echo "OK: director '$identity' ($user_id) heartbeat age=${AGE}s"
        OK=$((OK+1))
    fi
done < <(db_exec "$DB" "SELECT identity, user_id FROM agents WHERE role='director' AND status='active';")

echo ""
echo "=== Health Check Summary ==="
echo "OK:    $OK"
echo "Fixed: $FIXED"
