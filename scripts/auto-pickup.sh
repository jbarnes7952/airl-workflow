#!/usr/bin/env bash
# auto-pickup.sh — Idle director scans the queue and atomically claims the next issue.
# One-shot: exits immediately with one of:
#   CLAIMED <issue-ref> <project> <worker-id>
#   IDLE   (queue empty or all candidates have active workers on this arch)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

MAX_ATTEMPTS=3

# ── Resume check ────────────────────────────────────────────────────────────
# If a prior poll-loop run claimed an issue but the director session it spawned
# called us again (after seeing IDLE for the already-assigned row), re-emit
# CLAIMED so the director session can dispatch the pre-claimed work.
# This closes the poll-loop → director handoff gap: the shell claims atomically,
# the new Claude session re-discovers the claim via the same CLAIMED channel.
RESUME_CANDIDATE=$(db_exec "$DB" "
    SELECT iq.issue_ref ||'|'|| iq.project ||'|'|| iq.assigned_to
    FROM issue_queue iq
    WHERE iq.status = 'assigned'
      AND iq.assigned_to LIKE 'worker:%:${AIRL_USER}:${AIRL_ARCH}:%'
    ORDER BY iq.id ASC
    LIMIT 1;")
if [[ -n "$RESUME_CANDIDATE" ]]; then
    IFS='|' read -r RESUME_REF RESUME_PROJECT RESUME_WORKER <<< "$RESUME_CANDIDATE"
    echo "CLAIMED $RESUME_REF $RESUME_PROJECT $RESUME_WORKER"
    exit 0
fi

for attempt in $(seq 1 $MAX_ATTEMPTS); do
    CANDIDATE=$(db_exec "$DB" "
        SELECT iq.id ||'|'|| iq.issue_ref ||'|'|| iq.project
        FROM issue_queue iq
        WHERE iq.status='queued'
          AND (iq.arch_constraint IS NULL OR iq.arch_constraint='$AIRL_ARCH')
          AND (
              iq.job_type = 'verify'
              OR NOT EXISTS (
                  SELECT 1 FROM agents a
                  WHERE a.project = iq.project
                    AND a.role = 'worker'
                    AND a.status = 'active'
                    AND a.arch = '$AIRL_ARCH'
              )
          )
          AND (iq.blocked_by IS NULL OR EXISTS (
              SELECT 1 FROM issue_queue dep
              WHERE dep.issue_ref = iq.blocked_by
                AND dep.status = 'completed'
          ))
        ORDER BY iq.priority ASC, iq.id ASC
        LIMIT 1;")

    if [[ -z "$CANDIDATE" ]]; then
        TOTAL_QUEUED=$(db_exec "$DB" "SELECT COUNT(*) FROM issue_queue WHERE status='queued';")
        if [[ "$TOTAL_QUEUED" -eq 0 ]]; then
            echo "IDLE (queue is empty)"
            exit 0
        fi
        ARCH_BLOCKED=$(db_exec "$DB" "SELECT COUNT(*) FROM issue_queue WHERE status='queued' AND arch_constraint IS NOT NULL AND arch_constraint != '$AIRL_ARCH';")
        ALL_PROJECTS_BUSY=$(db_exec "$DB" "
            SELECT COUNT(*) FROM issue_queue iq
            WHERE iq.status='queued'
              AND (iq.arch_constraint IS NULL OR iq.arch_constraint='$AIRL_ARCH')
              AND EXISTS (
                  SELECT 1 FROM agents a
                  WHERE a.project=iq.project AND a.role='worker'
                    AND a.status='active' AND a.arch='$AIRL_ARCH'
              );")
        if [[ "$ARCH_BLOCKED" -gt 0 && "$ALL_PROJECTS_BUSY" -eq 0 ]]; then
            echo "IDLE ($ARCH_BLOCKED issue(s) queued but arch-constrained to a different arch, none for $AIRL_ARCH)"
        elif [[ "$ALL_PROJECTS_BUSY" -gt 0 ]]; then
            echo "IDLE ($ALL_PROJECTS_BUSY issue(s) queued but all their projects have active workers on $AIRL_ARCH)"
        else
            echo "IDLE ($TOTAL_QUEUED issue(s) queued but none claimable — check arch constraints and active workers)"
        fi
        exit 0
    fi

    IFS='|' read -r ISSUE_ID ISSUE_REF PROJECT <<< "$CANDIDATE"
    PROJECT_LOWER="$(echo "$PROJECT" | tr '[:upper:]' '[:lower:]')"
    WORKER_ID="worker:${PROJECT_LOWER}:${AIRL_USER}:${AIRL_ARCH}:01"
    REPO_PATH="$HOME/repos/$PROJECT"

    # Verify g3 available for non-AIRLOS projects
    if [[ "$PROJECT" != "AIRLOS" ]]; then
        if ! bash "$SCRIPT_DIR/verify-g3.sh" "$WORKER_ID" "$PROJECT" >/dev/null 2>&1; then
            echo "SKIP: g3-${AIRL_ARCH} not available for $PROJECT, skipping" >&2
            continue
        fi
    fi

    # Atomic claim: BEGIN EXCLUSIVE (WAL + busy_timeout handles concurrency)
    db_write_exec "$DB" "
        BEGIN EXCLUSIVE;
        UPDATE issue_queue
            SET status='assigned', assigned_to='$WORKER_ID', worker_user_id='$AIRL_USER', updated_at=datetime('now')
            WHERE id=$ISSUE_ID AND status='queued';
        INSERT OR IGNORE INTO agents (identity, role, project, user_id, arch, host)
            VALUES ('$WORKER_ID', 'worker', '$PROJECT', '$AIRL_USER', '$AIRL_ARCH', '$AIRL_HOST');
        UPDATE agents
            SET status='active', updated_at=datetime('now')
            WHERE identity='$WORKER_ID';
        COMMIT;"

    # Verify we won the race
    WINNER=$(db_exec "$DB" "SELECT assigned_to FROM issue_queue WHERE id=$ISSUE_ID;")
    if [[ "$WINNER" == "$WORKER_ID" ]]; then
        echo "CLAIMED $ISSUE_REF $PROJECT $WORKER_ID"
        exit 0
    fi
    # Another director claimed it -- try next candidate
done

TOTAL_QUEUED=$(db_exec "$DB" "SELECT COUNT(*) FROM issue_queue WHERE status='queued';")
if [[ "$TOTAL_QUEUED" -eq 0 ]]; then
    echo "IDLE (queue is empty)"
    exit 0
fi
ARCH_BLOCKED=$(db_exec "$DB" "SELECT COUNT(*) FROM issue_queue WHERE status='queued' AND arch_constraint IS NOT NULL AND arch_constraint != '$AIRL_ARCH';")
ALL_PROJECTS_BUSY=$(db_exec "$DB" "
    SELECT COUNT(*) FROM issue_queue iq
    WHERE iq.status='queued'
      AND (iq.arch_constraint IS NULL OR iq.arch_constraint='$AIRL_ARCH')
      AND EXISTS (
          SELECT 1 FROM agents a
          WHERE a.project=iq.project AND a.role='worker'
            AND a.status='active' AND a.arch='$AIRL_ARCH'
      );")
if [[ "$ARCH_BLOCKED" -gt 0 && "$ALL_PROJECTS_BUSY" -eq 0 ]]; then
    echo "IDLE ($ARCH_BLOCKED issue(s) queued but arch-constrained to a different arch, none for $AIRL_ARCH)"
elif [[ "$ALL_PROJECTS_BUSY" -gt 0 ]]; then
    echo "IDLE ($ALL_PROJECTS_BUSY issue(s) queued but all their projects have active workers on $AIRL_ARCH)"
else
    echo "IDLE ($TOTAL_QUEUED issue(s) queued but none claimable — check arch constraints and active workers)"
fi
exit 0
