#!/usr/bin/env bash
# Cleanup stale agent tmux panes.
#
# Usage:
#   cleanup-agent-panes.sh              # kill all stale agent panes (no active agents)
#   cleanup-agent-panes.sh --pane %42   # kill a specific pane by ID
#
# Stale pane detection: finds panes running the Claude Code binary (2.1.*)
# that are NOT the Director's own pane, and have no corresponding active
# agent in the workflow DB.
#
# Called from:
#   - SessionStart hook (clean orphans from prior sessions)
#   - Director after receiving shutdown_approved (kill specific pane)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
DB="${SCRIPT_DIR}/../../db/workflow.db"
TMUX="${TMUX_BIN:-/usr/bin/tmux}"

# ── Mode: kill specific pane ──────────────────────────────────────────────────
if [[ "${1:-}" == "--pane" && -n "${2:-}" ]]; then
    PANE_ID="$2"
    $TMUX kill-pane -t "$PANE_ID" 2>/dev/null && \
        echo "Killed pane $PANE_ID" || \
        echo "Pane $PANE_ID already gone"
    exit 0
fi

# ── Mode: clean all stale agent panes ─────────────────────────────────────────

# Get the Director's own pane (don't kill ourselves)
OWN_PANE="${TMUX_PANE:-}"

# List all panes running Claude Code (binary name pattern: 2.1.*)
AGENT_PANES=$($TMUX list-panes -a -F '#{pane_id} #{pane_current_command}' 2>/dev/null | \
    grep -E '2\.[0-9]+\.[0-9]+' | \
    awk '{print $1}' || true)

if [[ -z "$AGENT_PANES" ]]; then
    echo "No agent panes found"
    exit 0
fi

# Get active agent count from DB (if DB exists)
ACTIVE_COUNT=0
if [[ -f "$DB" ]]; then
    ACTIVE_COUNT=$(sqlite3 "$DB" "PRAGMA busy_timeout=5000; SELECT COUNT(*) FROM agents WHERE status='active' AND role != 'director';" 2>/dev/null || echo "0")
fi

KILLED=0
for PANE in $AGENT_PANES; do
    # Never kill our own pane
    if [[ "$PANE" == "$OWN_PANE" ]]; then
        continue
    fi

    # If there are active agents, be conservative — only kill if we have
    # more panes than active agents (some must be stale)
    # With 0 active agents, kill all agent panes
    if [[ "$ACTIVE_COUNT" -gt 0 ]]; then
        # Count remaining agent panes (excluding own)
        REMAINING=$(echo "$AGENT_PANES" | grep -v "^${OWN_PANE}$" | wc -l)
        if [[ "$REMAINING" -le "$ACTIVE_COUNT" ]]; then
            break  # Don't kill more — remaining panes may be active agents
        fi
    fi

    $TMUX kill-pane -t "$PANE" 2>/dev/null && KILLED=$((KILLED + 1)) || true
done

echo "Cleaned $KILLED stale agent pane(s)"
exit 0
