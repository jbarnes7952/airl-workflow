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

if [[ $# -lt 3 ]]; then
    echo "Usage: dispatch.sh <project> <issue-ref> <title> [priority]"
    echo "  project:    Project name (e.g., AIRL, CairLI, airline, AIRL_castle, airl_kafka_cli)"
    echo "  issue-ref:  Issue identifier (e.g., issue-42)"
    echo "  title:      Issue title"
    echo "  priority:   Optional priority (lower=higher; AIRL defaults to 10, others to 50)"
    exit 1
fi

PROJECT="$1"
ISSUE_REF="$2"
TITLE="$3"

# Default priority: 10 for AIRL, 50 for everything else
if [[ $# -ge 4 ]]; then
    PRIORITY="$4"
elif [[ "$PROJECT" == "AIRL" ]]; then
    PRIORITY=10
else
    PRIORITY=50
fi

# Validate project
VALID_PROJECTS="AIRL CairLI airline AIRL_castle airl_kafka_cli AirTraffic"
if ! echo "$VALID_PROJECTS" | grep -qw "$PROJECT"; then
    echo "Error: Unknown project '$PROJECT'. Valid: $VALID_PROJECTS"
    exit 1
fi

# Check for existing active Worker on this project
ACTIVE=$(sqlite3 "$DB" "SELECT identity FROM agents WHERE project='$PROJECT' AND role='worker' AND status='active' LIMIT 1;")
if [[ -n "$ACTIVE" ]]; then
    echo "Error: Worker '$ACTIVE' is already active for project '$PROJECT'."
    echo "Queue the issue and wait, or check if the Worker is blocked."
    # Still add to queue but don't assign
    sqlite3 "$DB" "INSERT INTO issue_queue (project, issue_ref, title, priority) VALUES ('$PROJECT', '$ISSUE_REF', '$TITLE', $PRIORITY);"
    echo "Issue '$ISSUE_REF' queued (not assigned — active Worker exists)."
    exit 0
fi

# Determine Worker identity
INSTANCE="01"
WORKER_ID="worker:${PROJECT,,}:$INSTANCE"

# Ensure Worker agent exists in the registry
sqlite3 "$DB" "INSERT OR IGNORE INTO agents (identity, role, project) VALUES ('$WORKER_ID', 'worker', '$PROJECT');"

# Verify g3 compiler for non-AIRL projects (§2.1 three-layer enforcement, layer 1)
bash "$SCRIPT_DIR/verify-g3.sh" "$WORKER_ID" "$PROJECT"

# Create the issue in the queue
sqlite3 "$DB" "INSERT INTO issue_queue (project, issue_ref, title, priority, status, assigned_to) VALUES ('$PROJECT', '$ISSUE_REF', '$TITLE', $PRIORITY, 'assigned', '$WORKER_ID');"

# Activate the Worker
sqlite3 "$DB" "UPDATE agents SET status='active', updated_at=datetime('now') WHERE identity='$WORKER_ID';"

# Determine repo path
case "$PROJECT" in
    AIRL)            REPO_PATH="~/repos/AIRL" ;;
    CairLI)          REPO_PATH="~/repos/CairLI" ;;
    airline)         REPO_PATH="~/repos/airline" ;;
    AIRL_castle)     REPO_PATH="~/repos/AIRL_castle" ;;
    airl_kafka_cli)  REPO_PATH="~/repos/airl_kafka_cli" ;;
    AirTraffic)      REPO_PATH="~/repos/AirTraffic" ;;
esac

# Create worktree record
WORKTREE_NAME="$WORKER_ID/$ISSUE_REF"
sqlite3 "$DB" "INSERT INTO worktrees (name, repo, issue_ref, worker_id) VALUES ('$WORKTREE_NAME', '$REPO_PATH', '$ISSUE_REF', '$WORKER_ID');"

bash "$SCRIPT_DIR/audit-log.sh" "supervisor:workflow:01" "dispatch" "$ISSUE_REF" "Dispatched to $WORKER_ID ($PROJECT, priority $PRIORITY)"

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
