#!/usr/bin/env bash
# Dispatch an issue to a project Worker
# Usage: dispatch.sh <project> <issue-ref> <title> [priority]
#
# Creates the issue in the queue, assigns a Worker, and updates state.
# Priority defaults to 50; repos/AIRL defaults to 10.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

if [[ $# -lt 3 ]]; then
    echo "Usage: dispatch.sh <project> <issue-ref> <title> [priority] [--verify] [--blocked-by <issue-ref>] [--arch <arch>]"
    echo "  project:      Project name (e.g., AIRL, CairLI, airline, AIRL_castle, airl_kafka_cli)"
    echo "  issue-ref:    Issue identifier (e.g., issue-42)"
    echo "  title:        Issue title"
    echo "  priority:     Optional priority (lower=higher; AIRL defaults to 10, others to 50)"
    echo "  --verify:     Dispatch as a verify job (no source changes, runs test suite only)"
    echo "  --blocked-by: Block this job until <issue-ref> is completed"
    echo "  --arch:       Restrict job to a specific architecture"
    exit 1
fi

PROJECT="$1"
ISSUE_REF="$2"
TITLE="$3"
shift 3

# Default priority: 10 for AIRL, 50 for everything else
if [[ "$PROJECT" == "AIRL" ]]; then
    PRIORITY=10
else
    PRIORITY=50
fi
JOB_TYPE="implement"
BLOCKED_BY=""
ARCH_CONSTRAINT=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --verify)       JOB_TYPE="verify"; shift ;;
        --blocked-by)   BLOCKED_BY="$2"; shift 2 ;;
        --arch)         ARCH_CONSTRAINT="$2"; shift 2 ;;
        *)
            if [[ "$1" =~ ^[0-9]+$ ]]; then
                PRIORITY="$1"; shift
            else
                echo "Unknown argument: $1"; exit 1
            fi
            ;;
    esac
done

# Build NULL-safe SQL values for optional columns
if [[ -n "$BLOCKED_BY" ]]; then
    BLOCKED_BY_VAL="'$BLOCKED_BY'"
else
    BLOCKED_BY_VAL="NULL"
fi
if [[ -n "$ARCH_CONSTRAINT" ]]; then
    ARCH_CONSTRAINT_VAL="'$ARCH_CONSTRAINT'"
else
    ARCH_CONSTRAINT_VAL="NULL"
fi

# Validate project — check if repo directory exists (supports dynamic project addition)
REPO_PATH="$HOME/repos/$PROJECT"
if [[ ! -d "$REPO_PATH" ]]; then
    echo "Error: No repo found at $REPO_PATH for project '$PROJECT'."
    echo "Known repos:"
    ls -d "$HOME/repos"/*/ 2>/dev/null | xargs -n1 basename | sort
    exit 1
fi

# Gate: refuse dispatch if *orphaned* unmerged worktrees exist for this project.
# Worktrees owned by an active worker are legitimate and do not block dispatch.
ORPHANED=$(git -C "$REPO_PATH" worktree list 2>/dev/null | tail -n +2 | while IFS= read -r line; do
    branch=$(echo "$line" | grep -oP '\[.*?\]' | tr -d '[]')
    [[ -z "$branch" ]] && continue
    # Skip if already merged
    git -C "$REPO_PATH" merge-base --is-ancestor "$branch" main &>/dev/null 2>&1 && continue
    # Skip if an active worker owns this branch (branch matches an active worker's issue-ref)
    OWNER=$(db_exec "$DB" "
        SELECT w.worker_id FROM worktrees w
        JOIN agents a ON a.identity = w.worker_id
        WHERE w.repo LIKE '%$PROJECT%'
          AND w.name LIKE '%$branch%'
          AND a.status = 'active'
        LIMIT 1;")
    [[ -n "$OWNER" ]] && continue
    echo "$branch"
done)
if [[ -n "$ORPHANED" ]]; then
    echo "Error: Orphaned unmerged worktrees found for '$PROJECT' (no active worker owns them):"
    echo "$ORPHANED" | sed 's/^/  /'
    echo "Merge or drop these before dispatching. Run: bash scripts/worktree-audit.sh"
    exit 1
fi

# Check for existing active Worker on this project (per-user, per-arch)
ACTIVE=$(db_exec "$DB" "SELECT identity FROM agents WHERE project='$PROJECT' AND role='worker' AND status='active' AND user_id='$AIRL_USER' AND arch='$AIRL_ARCH' LIMIT 1;")
if [[ -n "$ACTIVE" ]]; then
    echo "Error: Worker '$ACTIVE' is already active for project '$PROJECT'."
    echo "Queue the issue and wait, or check if the Worker is blocked."
    # Still add to queue but don't assign
    db_exec "$DB" "INSERT OR IGNORE INTO issue_queue (project, issue_ref, creator_id, title, priority, arch_constraint, job_type, blocked_by) VALUES ('$PROJECT', '$ISSUE_REF', '$AIRL_USER', '$TITLE', $PRIORITY, $ARCH_CONSTRAINT_VAL, '$JOB_TYPE', $BLOCKED_BY_VAL);"
    echo "Issue '$ISSUE_REF' queued (not assigned — active Worker exists)."
    exit 0
fi

# Determine Worker identity
INSTANCE="01"
WORKER_ID="worker:$(echo "$PROJECT" | tr '[:upper:]' '[:lower:]'):${AIRL_USER}:${AIRL_ARCH}:$INSTANCE"

# Verify g3 compiler for non-AIRL projects (§2.1 three-layer enforcement, layer 1)
bash "$SCRIPT_DIR/verify-g3.sh" "$WORKER_ID" "$PROJECT"

# Atomically: register agent, assign issue, activate worker
if [[ -n "${DIRECTOR_ID:-}" ]]; then
    PARENT_VAL="'${DIRECTOR_ID//\'/\'\'}'"
else
    PARENT_VAL="NULL"
fi
# Repo path uses convention: ~/repos/$PROJECT (validated above)
REPO_PATH="~/repos/$PROJECT"

# Create worktree record name (user-namespaced)
WORKTREE_NAME="${AIRL_USER}:worker:$(echo "$PROJECT" | tr '[:upper:]' '[:lower:]'):${INSTANCE}/${ISSUE_REF}"

# Atomically: register agent, assign issue, create worktree record
EXISTING_ISSUE=$(db_exec "$DB" "SELECT issue_ref FROM issue_queue WHERE issue_ref='$ISSUE_REF' AND project='$PROJECT';")
if [[ -n "$EXISTING_ISSUE" ]]; then
    db_exec "$DB" "
        BEGIN EXCLUSIVE;
        INSERT OR IGNORE INTO agents (identity, role, project, user_id, arch, host, parent_identity)
            VALUES ('$WORKER_ID', 'worker', '$PROJECT', '$AIRL_USER', '$AIRL_ARCH', '$AIRL_HOST', $PARENT_VAL);
        UPDATE agents SET status='active', updated_at=datetime('now')
            WHERE identity='$WORKER_ID' AND user_id='$AIRL_USER';
        UPDATE issue_queue SET status='assigned', assigned_to='$WORKER_ID', worker_user_id='$AIRL_USER', updated_at=datetime('now')
            WHERE issue_ref='$ISSUE_REF' AND project='$PROJECT';
        INSERT INTO worktrees (name, user_id, repo, issue_ref, worker_id) VALUES ('$WORKTREE_NAME', '$AIRL_USER', '$REPO_PATH', '$ISSUE_REF', '$WORKER_ID');
        COMMIT;"
else
    db_exec "$DB" "
        BEGIN EXCLUSIVE;
        INSERT OR IGNORE INTO agents (identity, role, project, user_id, arch, host, parent_identity)
            VALUES ('$WORKER_ID', 'worker', '$PROJECT', '$AIRL_USER', '$AIRL_ARCH', '$AIRL_HOST', $PARENT_VAL);
        UPDATE agents SET status='active', updated_at=datetime('now')
            WHERE identity='$WORKER_ID' AND user_id='$AIRL_USER';
        INSERT OR IGNORE INTO issue_queue (project, issue_ref, creator_id, worker_user_id, title, priority, status, assigned_to, arch_constraint, job_type, blocked_by)
            VALUES ('$PROJECT', '$ISSUE_REF', '$AIRL_USER', '$AIRL_USER', '$TITLE', $PRIORITY, 'assigned', '$WORKER_ID', $ARCH_CONSTRAINT_VAL, '$JOB_TYPE', $BLOCKED_BY_VAL);
        INSERT INTO worktrees (name, user_id, repo, issue_ref, worker_id) VALUES ('$WORKTREE_NAME', '$AIRL_USER', '$REPO_PATH', '$ISSUE_REF', '$WORKER_ID');
        COMMIT;"
fi

bash "$SCRIPT_DIR/audit-log.sh" "supervisor:workflow:01" "dispatch" "$ISSUE_REF" "Dispatched to $WORKER_ID ($PROJECT, priority $PRIORITY)"

# Slack notification
if [[ -n "${SLACK_NOTIFY_ENABLED:-}" ]]; then
    source "$SCRIPT_DIR/lib/slack-notify.sh" 2>/dev/null || true
    _TITLE_ESC="${TITLE//\"/\\\"}"
    slack_notify "dispatch" \
        "{\"issue_ref\":\"$ISSUE_REF\",\"project\":\"$PROJECT\",\"worker_id\":\"$WORKER_ID\",\"priority\":$PRIORITY,\"title\":\"$_TITLE_ESC\"}"
fi

echo "=== Dispatch Summary ==="
echo "Issue:    $ISSUE_REF — $TITLE"
echo "Project:  $PROJECT"
echo "Priority: $PRIORITY"
echo "Worker:   $WORKER_ID"
echo "Worktree: $WORKTREE_NAME"
echo "Repo:     $REPO_PATH"
echo ""
echo "Worker should create worktree:"
echo "  cd $REPO_PATH"
echo "  git worktree add -b $ISSUE_REF .worktrees/$WORKTREE_NAME"
