#!/usr/bin/env bash
# Query workflow state
# Usage: query.sh <command> [args...] [--all-users]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

if [[ ! -f "$DB" ]]; then
    echo "Error: Database not found at $DB. Run init-db.sh first."
    exit 1
fi

# Check for --all-users flag anywhere in args
ALL_USERS=false
FILTERED_ARGS=()
for arg in "$@"; do
    if [[ "$arg" == "--all-users" ]]; then
        ALL_USERS=true
    else
        FILTERED_ARGS+=("$arg")
    fi
done
set -- "${FILTERED_ARGS[@]+"${FILTERED_ARGS[@]}"}"

# User filter clause — empty when --all-users
USER_FILTER="AND user_id='$AIRL_USER'"
USER_LABEL="(user: $AIRL_USER)"
if [[ "$ALL_USERS" == "true" ]]; then
    USER_FILTER=""
    USER_LABEL="(all users)"
fi

COMMAND="${1:-help}"
shift || true

case "$COMMAND" in
    active-workers)
        echo "=== Active Workers $USER_LABEL ==="
        db_query "-header -column" "$DB" \
            "SELECT identity, project, user_id, status, updated_at FROM agents WHERE role='worker' AND status IN ('active','blocked') $USER_FILTER;"
        ;;

    issue-queue)
        PROJECT="${1:-}"
        ARCH_FILTER="AND (arch_constraint IS NULL OR arch_constraint = '$AIRL_ARCH')"
        echo "=== Issue Queue (arch: $AIRL_ARCH) ==="
        if [[ -n "$PROJECT" ]]; then
            db_query "-header -column" "$DB" \
                "SELECT issue_ref, project, creator_id, worker_user_id, title, priority, arch_constraint FROM issue_queue WHERE project='$PROJECT' AND status='queued' $ARCH_FILTER ORDER BY priority, id;"
        else
            db_query "-header -column" "$DB" \
                "SELECT issue_ref, project, creator_id, worker_user_id, title, priority, arch_constraint FROM issue_queue WHERE status='queued' $ARCH_FILTER ORDER BY priority, id;"
        fi
        STALE=$(db_exec "$DB" "SELECT COUNT(*) FROM issue_queue WHERE creator_id='default' AND status NOT IN ('completed','cancelled');" 2>/dev/null || echo 0)
        if [[ "$STALE" -gt 0 ]]; then
            echo ""
            echo "WARNING: $STALE stale 'default'-creator row(s) detected — run: bash scripts/health-check.sh"
        fi
        ;;

    worktrees)
        STATUS="${1:-}"
        echo "=== Worktrees $USER_LABEL ==="
        if [[ -n "$STATUS" ]]; then
            db_query "-header -column" "$DB" \
                "SELECT name, user_id, repo, issue_ref, worker_id, status FROM worktrees WHERE status='$STATUS' $USER_FILTER;"
        else
            db_query "-header -column" "$DB" \
                "SELECT name, user_id, repo, issue_ref, worker_id, status FROM worktrees WHERE 1=1 $USER_FILTER;"
        fi
        STALE=$(db_exec "$DB" "SELECT COUNT(*) FROM worktrees WHERE user_id='default' AND status NOT IN ('merged','abandoned','cancelled');" 2>/dev/null || echo 0)
        if [[ "$STALE" -gt 0 ]]; then
            echo ""
            echo "WARNING: $STALE stale 'default'-user row(s) detected — run: bash scripts/health-check.sh"
        fi
        ;;

    blocked)
        echo "=== Blocked Workers $USER_LABEL ==="
        db_query "-header -column" "$DB" \
            "SELECT bw.worker_id, bw.req_spec_id, rs.target_repo, rs.status AS spec_status
             FROM blocked_workers bw
             JOIN req_specs rs ON bw.req_spec_id = rs.spec_id
             WHERE bw.resolved = 0;"
        ;;

    approvals)
        STATUS="${1:-}"
        echo "=== Approval Specs $USER_LABEL ==="
        if [[ -n "$STATUS" ]]; then
            db_query "-header -column" "$DB" \
                "SELECT spec_id, project, user_id, issue_ref, worker_id, critic_status, merge_status FROM approval_specs WHERE merge_status='$STATUS' $USER_FILTER;"
        else
            db_query "-header -column" "$DB" \
                "SELECT spec_id, project, user_id, issue_ref, worker_id, critic_status, merge_status FROM approval_specs WHERE 1=1 $USER_FILTER;"
        fi
        ;;

    escalations)
        echo "=== Open Escalations $USER_LABEL ==="
        db_query "-header -column" "$DB" \
            "SELECT report_id, submission_type, user_id, worker_id, issue_ref, reason, recommended_action FROM escalations WHERE resolution_status='open' $USER_FILTER;"
        ;;

    agents)
        echo "=== All Agents $USER_LABEL ==="
        db_query "-header -column" "$DB" \
            "SELECT identity, role, project, user_id, status, updated_at FROM agents WHERE 1=1 $USER_FILTER ORDER BY role, project;"
        ;;

    audit)
        LIMIT="${1:-30}"
        echo "=== Audit Log (last $LIMIT entries) ==="
        db_query "-header -column" "$DB" \
            "SELECT id, actor, action, target, detail, logged_at FROM audit_log ORDER BY id DESC LIMIT $LIMIT;"
        ;;

    versions)
        echo "=== Project Versions ==="
        db_query "-header -column" "$DB" \
            "SELECT project, major || '.' || minor || '.' || patch AS version, updated_by, updated_at FROM project_versions ORDER BY project;"
        ;;

    version-history)
        PROJECT="${1:-}"
        echo "=== Version History ==="
        if [[ -n "$PROJECT" ]]; then
            db_query "-header -column" "$DB" \
                "SELECT project, from_version, to_version, bump_type, approval_spec, issue_ref, bumped_at FROM version_history WHERE project='$PROJECT' ORDER BY id DESC LIMIT 20;"
        else
            db_query "-header -column" "$DB" \
                "SELECT project, from_version, to_version, bump_type, approval_spec, issue_ref, bumped_at FROM version_history ORDER BY id DESC LIMIT 20;"
        fi
        ;;

    verify-queue)
        db_query "-column -header" "$DB" "
            SELECT iq.issue_ref, iq.title, iq.arch_constraint,
                   iq.blocked_by, dep.status as blocking_status
            FROM issue_queue iq
            LEFT JOIN issue_queue dep ON dep.issue_ref = iq.blocked_by
            WHERE iq.job_type = 'verify'
              AND iq.status != 'completed'
            ORDER BY iq.id;"
        ;;

    compiler-checks)
        echo "=== Compiler Checks ==="
        db_query "-header -column" "$DB" \
            "SELECT worker_id, project, CASE verified WHEN 1 THEN 'PASS' ELSE 'FAIL' END AS result, checked_at FROM compiler_checks ORDER BY checked_at DESC LIMIT 20;"
        ;;

    stats)
        echo "=== Workflow Statistics ==="
        echo -n "Issues queued:     "; db_exec "$DB" "SELECT COUNT(*) FROM issue_queue WHERE status='queued';"
        echo -n "Issues assigned:   "; db_exec "$DB" "SELECT COUNT(*) FROM issue_queue WHERE status='assigned';"
        echo -n "Issues completed:  "; db_exec "$DB" "SELECT COUNT(*) FROM issue_queue WHERE status='completed';"
        echo -n "Active workers:    "; db_exec "$DB" "SELECT COUNT(*) FROM agents WHERE role='worker' AND status='active';"
        echo -n "Blocked workers:   "; db_exec "$DB" "SELECT COUNT(*) FROM agents WHERE role='worker' AND status='blocked';"
        echo -n "Pending merges:    "; db_exec "$DB" "SELECT COUNT(*) FROM approval_specs WHERE merge_status='pending';"
        echo -n "Open escalations:  "; db_exec "$DB" "SELECT COUNT(*) FROM escalations WHERE resolution_status='open';"
        ;;

    help|*)
        echo "Usage: query.sh <command> [args...] [--all-users]"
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
        echo "  verify-queue            List pending cross-arch verify jobs"
  echo "  compiler-checks         List recent g3 compliance checks"
        echo "  stats                   Show workflow statistics"
        echo "  help                    Show this help"
        echo ""
        echo "Flags:"
        echo "  --all-users             Show state for all users (default: AIRL_USER=$AIRL_USER)"
        ;;
esac
