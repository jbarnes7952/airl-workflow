#!/usr/bin/env bash
# Relocate a freshly-spawned supervisor's tmux pane into a dedicated
# tmux session, so the Director's session stays uncluttered.
#
# Mac-only. No-op on any other host. Never kills sessions.
# Target session is $SUPERVISOR_TMUX_SESSION (default "6").
#
# Usage: relocate-supervisor-pane.sh <team-name> <agent-name>
set -u

if [[ "$(hostname -s 2>/dev/null)" != "Mac" ]]; then
    exit 0
fi

TEAM="${1:-}"
AGENT="${2:-}"
if [[ -z "$TEAM" || -z "$AGENT" ]]; then
    exit 0
fi

CONFIG="$HOME/.claude/teams/$TEAM/config.json"
TARGET_SESSION="${SUPERVISOR_TMUX_SESSION:-6}"

get_pane_id() {
    [[ -f "$CONFIG" ]] || { echo ""; return; }
    python3 - "$CONFIG" "$AGENT" <<'PY' 2>/dev/null || echo ""
import json, sys
cfg_path, agent_name = sys.argv[1], sys.argv[2]
try:
    with open(cfg_path) as f:
        cfg = json.load(f)
except Exception:
    sys.exit(0)
for m in cfg.get("members", []):
    if m.get("name") == agent_name:
        print(m.get("tmuxPaneId", ""))
        break
PY
}

PANE_ID=""
for _ in 1 2 3 4 5 6; do
    PANE_ID="$(get_pane_id)"
    [[ -n "$PANE_ID" ]] && break
    sleep 0.5
done

if [[ -z "$PANE_ID" ]]; then
    exit 0
fi

if ! tmux display-message -t "$PANE_ID" -p '#{pane_id}' >/dev/null 2>&1; then
    exit 0
fi

CURRENT_SESSION="$(tmux display-message -t "$PANE_ID" -p '#{session_name}' 2>/dev/null || echo "")"
if [[ "$CURRENT_SESSION" == "$TARGET_SESSION" ]]; then
    exit 0
fi

if ! tmux has-session -t "$TARGET_SESSION" 2>/dev/null; then
    tmux new-session -d -s "$TARGET_SESSION" -x 200 -y 50 2>/dev/null || true
fi

tmux break-pane -d -s "$PANE_ID" -t "${TARGET_SESSION}:" 2>/dev/null || true

exit 0
