#!/usr/bin/env bash
# Query workflow state
# Usage: query.sh <command> [args...]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"

if [[ ! -f "$DB" ]]; then
    echo "Error: Database not found at $DB. Run init-db.sh first."
    exit 1
fi

COMMAND="${1:-help}"
shift || true

case "$COMMAND" in
    active-workers)
        echo "=== Active Workers ==="
        sqlite3 -header -column "$DB" \
            "SELECT identity, project, status, updated_at FROM agents WHERE role='worker' AND status IN ('active','blocked');"
        ;;

    issue-queue)
        PROJECT="${1:-}"
        echo "=== Issue Queue ==="
        if [[ -n "$PROJECT" ]]; then
            sqlite3 -header -column "$DB" \
                "SELECT issue_ref, project, title, priority, status, assigned_to FROM issue_queue WHERE project='$PROJECT' ORDER BY priority, id;"
        else
            sqlite3 -header -column "$DB" \
                "SELECT issue_ref, project, title, priority, status, assigned_to FROM issue_queue ORDER BY priority, id;"
        fi
        ;;

    worktrees)
        STATUS="${1:-}"
        echo "=== Worktrees ==="
        if [[ -n "$STATUS" ]]; then
            sqlite3 -header -column "$DB" \
                "SELECT name, repo, issue_ref, worker_id, status FROM worktrees WHERE status='$STATUS';"
        else
            sqlite3 -header -column "$DB" \
                "SELECT name, repo, issue_ref, worker_id, status FROM worktrees;"
        fi
        ;;

    blocked)
        echo "=== Blocked Workers ==="
        sqlite3 -header -column "$DB" \
            "SELECT bw.worker_id, bw.req_spec_id, rs.target_repo, rs.status AS spec_status
             FROM blocked_workers bw
             JOIN req_specs rs ON bw.req_spec_id = rs.spec_id
             WHERE bw.resolved = 0;"
        ;;

    approvals)
        STATUS="${1:-}"
        echo "=== Approval Specs ==="
        if [[ -n "$STATUS" ]]; then
            sqlite3 -header -column "$DB" \
                "SELECT spec_id, project, issue_ref, worker_id, critic_status, merge_status FROM approval_specs WHERE merge_status='$STATUS';"
        else
            sqlite3 -header -column "$DB" \
                "SELECT spec_id, project, issue_ref, worker_id, critic_status, merge_status FROM approval_specs;"
        fi
        ;;

    escalations)
        echo "=== Open Escalations ==="
        sqlite3 -header -column "$DB" \
            "SELECT report_id, submission_type, worker_id, issue_ref, reason, recommended_action FROM escalations WHERE resolution_status='open';"
        ;;

    agents)
        echo "=== All Agents ==="
        sqlite3 -header -column "$DB" \
            "SELECT identity, role, project, status, updated_at FROM agents ORDER BY role, project;"
        ;;

    audit)
        LIMIT="${1:-30}"
        echo "=== Audit Log (last $LIMIT entries) ==="
        sqlite3 -header -column "$DB" \
            "SELECT id, actor, action, target, detail, logged_at FROM audit_log ORDER BY id DESC LIMIT $LIMIT;"
        ;;

    versions)
        echo "=== Project Versions ==="
        sqlite3 -header -column "$DB" \
            "SELECT project, major || '.' || minor || '.' || patch AS version, updated_by, updated_at FROM project_versions ORDER BY project;"
        ;;

    version-history)
        PROJECT="${1:-}"
        echo "=== Version History ==="
        if [[ -n "$PROJECT" ]]; then
            sqlite3 -header -column "$DB" \
                "SELECT project, from_version, to_version, bump_type, approval_spec, issue_ref, bumped_at FROM version_history WHERE project='$PROJECT' ORDER BY id DESC LIMIT 20;"
        else
            sqlite3 -header -column "$DB" \
                "SELECT project, from_version, to_version, bump_type, approval_spec, issue_ref, bumped_at FROM version_history ORDER BY id DESC LIMIT 20;"
        fi
        ;;

    compiler-checks)
        echo "=== Compiler Checks ==="
        sqlite3 -header -column "$DB" \
            "SELECT worker_id, project, CASE verified WHEN 1 THEN 'PASS' ELSE 'FAIL' END AS result, checked_at FROM compiler_checks ORDER BY checked_at DESC LIMIT 20;"
        ;;

    stats)
        echo "=== Workflow Statistics ==="
        echo -n "Issues queued:     "; sqlite3 "$DB" "SELECT COUNT(*) FROM issue_queue WHERE status='queued';"
        echo -n "Issues assigned:   "; sqlite3 "$DB" "SELECT COUNT(*) FROM issue_queue WHERE status='assigned';"
        echo -n "Issues completed:  "; sqlite3 "$DB" "SELECT COUNT(*) FROM issue_queue WHERE status='completed';"
        echo -n "Active workers:    "; sqlite3 "$DB" "SELECT COUNT(*) FROM agents WHERE role='worker' AND status='active';"
        echo -n "Blocked workers:   "; sqlite3 "$DB" "SELECT COUNT(*) FROM agents WHERE role='worker' AND status='blocked';"
        echo -n "Pending merges:    "; sqlite3 "$DB" "SELECT COUNT(*) FROM approval_specs WHERE merge_status='pending';"
        echo -n "Open escalations:  "; sqlite3 "$DB" "SELECT COUNT(*) FROM escalations WHERE resolution_status='open';"
        ;;

    help|*)
        echo "Usage: query.sh <command> [args...]"
        echo ""
        echo "Commands:"
        echo "  active-workers          List currently active/blocked Workers"
        echo "  issue-queue [project]   List issues in the queue"
        echo "  worktrees [status]      List worktrees (optionally filter by status)"
        echo "  blocked                 List blocked Workers and their dependencies"
        echo "  approvals [status]      List Approval Specs (optionally filter by merge_status)"
        echo "  escalations             List open escalations"
        echo "  agents                  List all registered agents"
        echo "  audit [limit]           Show recent audit log entries (default 30)"
        echo "  versions                Show current project versions"
        echo "  version-history [proj]  Show version bump history"
        echo "  compiler-checks         List recent g3 compliance checks"
        echo "  stats                   Show workflow statistics"
        echo "  help                    Show this help"
        ;;
esac
