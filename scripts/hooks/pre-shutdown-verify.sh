#!/usr/bin/env bash
# PreToolUse hook: block shutdown_request SendMessages unless the target agent
# has no active worktrees or workers. Forces the operator to verify before
# killing agents that might have in-progress work.
#
# Exit 0 = allow. Exit 2 = block with message shown to Claude.
set -euo pipefail

DB="/mnt/b6d8b397-9fc1-42ac-a0da-8664a73d4ee9/airl-workflow/db/workflow.db"
INPUT="$(cat)"

# Extract the message content — only gate shutdown_request
MESSAGE="$(echo "$INPUT" | python3 -c "
import sys, json
d = json.load(sys.stdin)
ti = d.get('tool_input', {})
msg = ti.get('message', '')
if isinstance(msg, dict):
    if msg.get('type') == 'shutdown_request':
        print('shutdown')
    else:
        print('')
elif 'shutdown_request' in str(msg):
    print('shutdown')
else:
    print('')
" 2>/dev/null || echo "")"

if [[ "$MESSAGE" != "shutdown" ]]; then
    exit 0
fi

# Extract the target agent name
TARGET="$(echo "$INPUT" | python3 -c "
import sys, json
d = json.load(sys.stdin)
print(d.get('tool_input', {}).get('to', ''))
" 2>/dev/null || echo "")"

if [[ -z "$TARGET" ]]; then
    exit 0
fi

# Resolve the agent's project from the DB (if registered)
AGENT_PROJECT=$(sqlite3 -cmd ".timeout 5000" "$DB" "
    SELECT COALESCE(project,'') FROM agents
    WHERE identity='${TARGET}' AND user_id='jbarnes' LIMIT 1;
" 2>/dev/null || echo "")

PROBLEMS=""

# Check 1: active worktrees matching agent name, identity, or project
ACTIVE_WT=$(sqlite3 -cmd ".timeout 5000" "$DB" "
    SELECT COUNT(*) FROM worktrees
    WHERE (worker_id LIKE '%${TARGET}%' OR name LIKE '%${TARGET}%'
           $([ -n "$AGENT_PROJECT" ] && echo "OR repo LIKE '%${AGENT_PROJECT}%'"))
    AND status IN ('active', 'submitted')
    AND user_id='jbarnes';
" 2>/dev/null || echo "0")

if [[ "$ACTIVE_WT" -gt 0 ]]; then
    WT_LIST=$(sqlite3 -cmd ".timeout 5000" "$DB" "
        SELECT name || ' (' || status || ', ' || issue_ref || ')'
        FROM worktrees
        WHERE (worker_id LIKE '%${TARGET}%' OR name LIKE '%${TARGET}%'
               $([ -n "$AGENT_PROJECT" ] && echo "OR repo LIKE '%${AGENT_PROJECT}%'"))
        AND status IN ('active', 'submitted')
        AND user_id='jbarnes';
    " 2>/dev/null || echo "(query failed)")
    PROBLEMS="${PROBLEMS}Active worktrees (${ACTIVE_WT}):\n${WT_LIST}\n\n"
fi

# Check 2: active agents that are children or the target itself
ACTIVE_WORKERS=$(sqlite3 -cmd ".timeout 5000" "$DB" "
    SELECT COUNT(*) FROM agents
    WHERE status='active'
    AND (parent_identity LIKE '%${TARGET}%' OR identity='${TARGET}')
    AND user_id='jbarnes';
" 2>/dev/null || echo "0")

if [[ "$ACTIVE_WORKERS" -gt 0 ]]; then
    WORKER_LIST=$(sqlite3 -cmd ".timeout 5000" "$DB" "
        SELECT identity || ' (' || role || ', ' || COALESCE(project,'no-project') || ')'
        FROM agents
        WHERE status='active'
        AND (parent_identity LIKE '%${TARGET}%' OR identity='${TARGET}')
        AND user_id='jbarnes';
    " 2>/dev/null || echo "(query failed)")
    PROBLEMS="${PROBLEMS}Active agents (${ACTIVE_WORKERS}):\n${WORKER_LIST}\n\n"
fi

# Check 3: worktree directories on disk for the agent's project
if [[ -n "$AGENT_PROJECT" ]]; then
    REPO_PATH="$HOME/repos/$AGENT_PROJECT"
    if [[ -d "$REPO_PATH/.worktrees" ]]; then
        DISK_WT=$(find "$REPO_PATH/.worktrees" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l)
        if [[ "$DISK_WT" -gt 0 ]]; then
            DISK_LIST=$(find "$REPO_PATH/.worktrees" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null)
            PROBLEMS="${PROBLEMS}Worktree directories on disk (${DISK_WT}) in ${REPO_PATH}/.worktrees/:\n${DISK_LIST}\n\n"
        fi
    fi
fi

if [[ -n "$PROBLEMS" ]]; then
    cat <<EOF
SHUTDOWN BLOCKED — agent '${TARGET}' may have in-progress work.

$(echo -e "$PROBLEMS")
Before shutting down, verify:
  1. No uncommitted changes in worktrees (git status in each)
  2. No active workers spawned by this agent
  3. The operator has approved the shutdown

Check the state, then ask the operator before proceeding.
EOF
    exit 2
fi

# No active work found — allow shutdown
exit 0
