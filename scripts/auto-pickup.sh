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

for attempt in $(seq 1 $MAX_ATTEMPTS); do
    CANDIDATE=$(sqlite3 "$DB" "
        SELECT iq.id ||'|'|| iq.issue_ref ||'|'|| iq.project
        FROM issue_queue iq
        WHERE iq.status='queued'
          AND iq.user_id='$AIRL_USER'
          AND (iq.arch_constraint IS NULL OR iq.arch_constraint='$AIRL_ARCH')
          AND NOT EXISTS (
              SELECT 1 FROM agents a
              WHERE a.project = iq.project
                AND a.role = 'worker'
                AND a.status = 'active'
                AND a.user_id = '$AIRL_USER'
                AND a.arch = '$AIRL_ARCH'
          )
        ORDER BY iq.priority ASC, iq.id ASC
        LIMIT 1;")

    if [[ -z "$CANDIDATE" ]]; then
        echo "IDLE"
        exit 0
    fi

    IFS='|' read -r ISSUE_ID ISSUE_REF PROJECT <<< "$CANDIDATE"
    PROJECT_LOWER="${PROJECT,,}"
    WORKER_ID="worker:${PROJECT_LOWER}:${AIRL_USER}:${AIRL_ARCH}:01"
    REPO_PATH="$HOME/repos/$PROJECT"

    # Verify g3 available for non-core projects
    if [[ "$PROJECT" != "AIRL" && "$PROJECT" != "AIRLOS" ]]; then
        if ! bash "$SCRIPT_DIR/verify-g3.sh" "$WORKER_ID" "$PROJECT" >/dev/null 2>&1; then
            echo "SKIP: g3-${AIRL_ARCH} not available for $PROJECT, skipping" >&2
            continue
        fi
    fi

    # Atomic claim: flock + BEGIN EXCLUSIVE
    db_write_exec "$DB" "
        BEGIN EXCLUSIVE;
        UPDATE issue_queue
            SET status='assigned', assigned_to='$WORKER_ID', updated_at=datetime('now')
            WHERE id=$ISSUE_ID AND status='queued' AND user_id='$AIRL_USER';
        INSERT OR IGNORE INTO agents (identity, role, project, user_id, arch, host)
            VALUES ('$WORKER_ID', 'worker', '$PROJECT', '$AIRL_USER', '$AIRL_ARCH', '$AIRL_HOST');
        UPDATE agents
            SET status='active', updated_at=datetime('now')
            WHERE identity='$WORKER_ID' AND user_id='$AIRL_USER';
        COMMIT;"

    # Verify we won the race
    WINNER=$(sqlite3 "$DB" "SELECT assigned_to FROM issue_queue WHERE id=$ISSUE_ID;")
    if [[ "$WINNER" == "$WORKER_ID" ]]; then
        echo "CLAIMED $ISSUE_REF $PROJECT $WORKER_ID"
        exit 0
    fi
    # Another director claimed it -- try next candidate
done

echo "IDLE"
exit 0
