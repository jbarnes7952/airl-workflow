#!/usr/bin/env bash
# =============================================================================
# Dynamic tmux relayout for Director + Supervisor panes
# =============================================================================
# Reads team config, counts active supervisor panes, and resizes them:
#   ≤3 supervisors → 2 columns (director left, supervisors stacked right)
#   4+ supervisors → 3 columns (director left, first half middle, rest right)
#
# SAFETY: This script ONLY resizes panes. It never kills, breaks, joins,
# or moves panes. It never creates or destroys windows.
#
# Usage: bash scripts/relayout.sh [team-name]
# =============================================================================
set -euo pipefail

TEAMS_DIR="$HOME/.claude/teams"

# ── Resolve team name ─────────────────────────────────────────────────────────
TEAM="${1:-}"
if [[ -z "$TEAM" ]]; then
    TEAM=$(ls "$TEAMS_DIR" 2>/dev/null | head -1)
    if [[ -z "$TEAM" ]]; then
        echo "Error: No teams found in $TEAMS_DIR" >&2
        exit 1
    fi
fi

CONFIG="$TEAMS_DIR/$TEAM/config.json"
if [[ ! -f "$CONFIG" ]]; then
    echo "Error: Team config not found: $CONFIG" >&2
    exit 1
fi

# ── Parse team config ─────────────────────────────────────────────────────────
read_panes() {
    python3 -c "
import json
with open('$CONFIG') as f:
    cfg = json.load(f)
for m in cfg.get('members', []):
    pane = m.get('tmuxPaneId', '')
    name = m.get('name', '')
    if pane and name != 'team-lead':
        print(f'{pane} {name}')
"
}

get_director_pane() {
    python3 -c "
import json
with open('$CONFIG') as f:
    cfg = json.load(f)
for m in cfg.get('members', []):
    if m.get('name') == 'team-lead':
        p = m.get('tmuxPaneId', '')
        if p:
            print(p)
            break
" 2>/dev/null
}

pane_exists() {
    tmux display-message -t "$1" -p '#{pane_id}' &>/dev/null
}

# ── Gather state ──────────────────────────────────────────────────────────────
DIRECTOR_PANE=$(get_director_pane)
if [[ -z "$DIRECTOR_PANE" ]]; then
    # Fallback: find pane not owned by any supervisor
    ALL_PANES=$(tmux list-panes -F '#{pane_id}' 2>/dev/null)
    SUP_PANES=$(read_panes | awk '{print $1}')
    DIRECTOR_PANE=$(comm -23 <(echo "$ALL_PANES" | sort) <(echo "$SUP_PANES" | sort) | head -1)
fi

if [[ -z "$DIRECTOR_PANE" ]]; then
    echo "Error: Could not determine director pane" >&2
    exit 1
fi

SUPERVISOR_PANES=()
SUPERVISOR_NAMES=()
while IFS=' ' read -r pane_id name; do
    if pane_exists "$pane_id"; then
        SUPERVISOR_PANES+=("$pane_id")
        SUPERVISOR_NAMES+=("$name")
    fi
done < <(read_panes)

NUM_SUPERVISORS=${#SUPERVISOR_PANES[@]}

echo "Team: $TEAM"
echo "Director: $DIRECTOR_PANE"
echo "Supervisors: $NUM_SUPERVISORS (${SUPERVISOR_NAMES[*]:-none})"

# ── Get window dimensions ─────────────────────────────────────────────────────
WIN_W=$(tmux display-message -t "$DIRECTOR_PANE" -p '#{window_width}')
WIN_H=$(tmux display-message -t "$DIRECTOR_PANE" -p '#{window_height}')
echo "Window: ${WIN_W}x${WIN_H}"

if (( NUM_SUPERVISORS == 0 )); then
    echo "No supervisors — nothing to resize."
    exit 0
fi

# ── Resize only ───────────────────────────────────────────────────────────────
# Strategy: just resize the director pane width and supervisor pane heights.
# Claude Code's team backend handles pane creation/positioning.
# We only adjust proportions.

if (( NUM_SUPERVISORS <= 3 )); then
    DIR_W=$(( WIN_W * 33 / 100 ))
    echo "Layout: 2 columns (director=${DIR_W})"
else
    DIR_W=$(( WIN_W * 25 / 100 ))
    echo "Layout: 3 columns (director=${DIR_W})"
fi

# Resize director width
tmux resize-pane -t "$DIRECTOR_PANE" -x "$DIR_W" 2>/dev/null || true

# Even out supervisor heights
sup_borders=$(( NUM_SUPERVISORS - 1 ))
sup_h=$(( (WIN_H - sup_borders) / NUM_SUPERVISORS ))
for (( i=0; i<NUM_SUPERVISORS - 1; i++ )); do
    tmux resize-pane -t "${SUPERVISOR_PANES[$i]}" -y "$sup_h" 2>/dev/null || true
done

echo "Done."
