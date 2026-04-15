#!/usr/bin/env bash
# Detect stale Workers and worktrees
# Usage: check-stale.sh [--hours N] [--reclaim]
#
# A Worker/worktree is considered stale if its updated_at is older than
# the threshold (default: 24 hours).
#
# --hours N:  Set staleness threshold (default: 24)
# --reclaim:  Mark stale Workers as idle and worktrees as abandoned
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

HOURS=24
RECLAIM=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --hours) HOURS="$2"; shift 2 ;;
        --reclaim) RECLAIM="true"; shift ;;
        *) echo "Usage: check-stale.sh [--hours N] [--reclaim]"; exit 1 ;;
    esac
done

echo "=== Stale Check (threshold: ${HOURS}h) ==="
echo ""

# Find stale active/blocked Workers
STALE_WORKERS=$(db_exec "$DB" "SELECT identity, project, status, updated_at FROM agents WHERE role='worker' AND status IN ('active','blocked') AND updated_at < datetime('now', '-$HOURS hours');")

if [[ -z "$STALE_WORKERS" ]]; then
    echo "No stale Workers found."
else
    echo "Stale Workers:"
    db_query "-header -column" "$DB" "SELECT identity, project, status, updated_at FROM agents WHERE role='worker' AND status IN ('active','blocked') AND updated_at < datetime('now', '-$HOURS hours');"
    echo ""
fi

# Find stale active worktrees
STALE_WORKTREES=$(db_exec "$DB" "SELECT name, repo, issue_ref, worker_id, status, updated_at FROM worktrees WHERE status='active' AND updated_at < datetime('now', '-$HOURS hours');")

if [[ -z "$STALE_WORKTREES" ]]; then
    echo "No stale worktrees found."
else
    echo "Stale Worktrees:"
    db_query "-header -column" "$DB" "SELECT name, repo, issue_ref, worker_id, updated_at FROM worktrees WHERE status='active' AND updated_at < datetime('now', '-$HOURS hours');"
    echo ""
fi

if [[ -n "$RECLAIM" ]]; then
    echo "--- Reclaiming stale resources ---"

    # Mark stale Workers as idle
    RECLAIMED_WORKERS=$(db_exec "$DB" "SELECT COUNT(*) FROM agents WHERE role='worker' AND status IN ('active','blocked') AND updated_at < datetime('now', '-$HOURS hours');")
    db_exec "$DB" "UPDATE agents SET status='idle', updated_at=datetime('now') WHERE role='worker' AND status IN ('active','blocked') AND updated_at < datetime('now', '-$HOURS hours');"

    # Mark stale active worktrees as abandoned
    RECLAIMED_WORKTREES=$(db_exec "$DB" "SELECT COUNT(*) FROM worktrees WHERE status='active' AND updated_at < datetime('now', '-$HOURS hours');")
    db_exec "$DB" "UPDATE worktrees SET status='abandoned', updated_at=datetime('now') WHERE status='active' AND updated_at < datetime('now', '-$HOURS hours');"

    # Re-queue their issues
    db_exec "$DB" "UPDATE issue_queue SET status='queued', assigned_to=NULL, updated_at=datetime('now') WHERE status='assigned' AND assigned_to IN (SELECT identity FROM agents WHERE role='worker' AND status='idle' AND updated_at >= datetime('now', '-1 minute'));"

    bash "$SCRIPT_DIR/audit-log.sh" "system" "reclaim-stale" "threshold-${HOURS}h" "Reclaimed $RECLAIMED_WORKERS workers, $RECLAIMED_WORKTREES worktrees"

    echo "Reclaimed: $RECLAIMED_WORKERS workers, $RECLAIMED_WORKTREES worktrees"
    echo "Their issues have been re-queued for reassignment."
else
    if [[ -n "$STALE_WORKERS" || -n "$STALE_WORKTREES" ]]; then
        echo "To reclaim stale resources: bash scripts/check-stale.sh --hours $HOURS --reclaim"
    fi
fi
