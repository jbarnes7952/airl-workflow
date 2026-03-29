#!/usr/bin/env bash
# =============================================================================
# AIRL Multi-Agent Workflow — tmux Layout
# =============================================================================
# Layout (ultrawide 21:9):
#
#  COL 1 (~22%)         COL 2 (~45%)              COL 3 (~33%)
# ┌──────────────┬───────────────────────┬──────────────────────┐
# │  SUPERVISOR  │    WORKER: AIRL       │      APPROVER        │
# │              ├───────────────────────┤                      │
# │              │    WORKER: CairLI     ├──────────────────────┤
# │              ├───────────────────────┤      CRITIC          │
# │              │    WORKER: airline    │                      │
# │   MERGER     ├───────────────────────┤                      │
# │              │    WORKER: AIRL_castle│                      │
# │              ├───────────────────────┤                      │
# │              │    WORKER: airl_kafka │                      │
# └──────────────┴───────────────────────┴──────────────────────┘
#
# Usage:
#   ./airl-agents.sh              — create session, init DB, launch all agents, attach
#   ./airl-agents.sh attach       — attach to existing session
#   ./airl-agents.sh kill         — kill session
#   ./airl-agents.sh status       — show pane layout
#
# Requirements:
#   tmux >= 2.3
#   CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=1 in environment or ~/.claude.json
# =============================================================================

set -euo pipefail

SESSION="airl-agents"
REPOS_DIR="${REPOS_DIR:-$HOME/repos}"
WORKFLOW_DIR="${WORKFLOW_DIR:-$REPOS_DIR/airl-workflow}"
WINDOW="workflow"

# Column width percentages (col3 = remainder)
COL1_PCT=22
COL2_PCT=45

# Worker repos in display order (top to bottom in col 2)
WORKER_REPOS=(
  "AIRL"
  "CairLI"
  "airline"
  "AIRL_castle"
  "airl_kafka_cli"
)

# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------

log()  { echo "  [airl] $*"; }
warn() { echo "  [warn] $*" >&2; }

require_tmux() {
  if ! command -v tmux &>/dev/null; then
    echo "Error: tmux is not installed." >&2
    exit 1
  fi
  if [[ -n "${TMUX:-}" ]]; then
    echo "Error: Already inside a tmux session." >&2
    echo "Run this from a regular terminal, not from within tmux." >&2
    exit 1
  fi
}

session_exists() {
  tmux has-session -t "$SESSION" 2>/dev/null
}

title_pane() {
  tmux select-pane -t "$1" -T "$2"
}

send_to() {
  local pane_id="$1"; shift
  tmux send-keys -t "$pane_id" "$*" Enter
}

banner() {
  local pane_id="$1"
  local label="$2"
  # Simple ASCII banner safe for all locales
  send_to "$pane_id" "clear && printf '=%.0s' {1..34} && echo && printf '  %-30s  \n' '$label' && printf '=%.0s' {1..34} && echo"
}

print_status() {
  if ! session_exists; then
    echo "Session '$SESSION' does not exist."
    return
  fi
  echo ""
  echo "  AIRL Agent Session: $SESSION"
  echo "  ─────────────────────────────────────────"
  tmux list-panes -t "$SESSION:$WINDOW" -F \
    "  pane #{pane_index}  [#{pane_title}]  #{pane_width}x#{pane_height}"
  echo ""
}

# -----------------------------------------------------------------------------
# Layout builder — uses absolute cell counts for reliability across tmux versions
# -----------------------------------------------------------------------------

build_layout() {
  log "Creating tmux session: $SESSION"
  tmux new-session -d -s "$SESSION" -n "$WINDOW" -c "$REPOS_DIR"

  # Give tmux a moment to initialise the session geometry
  sleep 0.2

  # ── Read actual terminal dimensions ──────────────────────────────
  local W H
  W=$(tmux display-message -p -t "$SESSION:$WINDOW" "#{window_width}")
  H=$(tmux display-message -p -t "$SESSION:$WINDOW" "#{window_height}")
  log "Window size: ${W}x${H}"

  # ── Compute column widths in cells ───────────────────────────────
  # Each vertical border costs 1 cell; 3 columns = 2 borders
  local col1_w=$(( W * COL1_PCT / 100 ))
  local col2_w=$(( W * COL2_PCT / 100 ))
  local col3_w=$(( W - col1_w - col2_w - 2 ))

  # ── Compute row heights ──────────────────────────────────────────
  local num_workers=${#WORKER_REPOS[@]}
  # Each horizontal border costs 1 cell
  local supervisor_h=$(( H * 60 / 100 ))
  local merger_h=$(( H - supervisor_h - 1 ))
  # Workers share full height; borders between them = (num_workers-1)
  local worker_h=$(( (H - (num_workers - 1)) / num_workers ))
  local approver_h=$(( H * 55 / 100 ))
  local critic_h=$(( H - approver_h - 1 ))

  log "col widths: col1=${col1_w} col2=${col2_w} col3=${col3_w}"
  log "row heights: supervisor=${supervisor_h} merger=${merger_h} worker=${worker_h} approver=${approver_h} critic=${critic_h}"

  # Sanity: need at least 3 lines per pane
  if (( worker_h < 3 )); then
    warn "Terminal too short for ${num_workers} worker panes (worker_h=${worker_h}). Increase terminal height."
    tmux kill-session -t "$SESSION"
    exit 1
  fi

  # ── Step 1: Create 3 columns ─────────────────────────────────────
  # pane 0 starts as full window → becomes COL1
  local P_COL1
  P_COL1=$(tmux display-message -p -t "$SESSION:$WINDOW.0" "#{pane_id}")

  # Split right of COL1 → COL2 gets col2_w cells
  local P_COL2
  P_COL2=$(tmux split-window -h -t "$P_COL1" -l "$col2_w" \
    -c "$REPOS_DIR" -P -F "#{pane_id}")

  # Split right of COL2 → COL3 gets col3_w cells
  local P_COL3
  P_COL3=$(tmux split-window -h -t "$P_COL2" -l "$col3_w" \
    -c "$REPOS_DIR" -P -F "#{pane_id}")

  log "Columns: COL1=$P_COL1 COL2=$P_COL2 COL3=$P_COL3"

  # ── Step 2: COL1 → SUPERVISOR (top) + MERGER (bottom) ────────────
  local P_SUPERVISOR="$P_COL1"
  local P_MERGER
  P_MERGER=$(tmux split-window -v -t "$P_COL1" -l "$merger_h" \
    -c "$REPOS_DIR" -P -F "#{pane_id}")

  title_pane "$P_SUPERVISOR" "SUPERVISOR"
  title_pane "$P_MERGER"     "MERGER"

  # ── Step 3: COL2 → one pane per worker ───────────────────────────
  # Strategy: always split the *first* worker pane, pushing content down.
  # This keeps splits predictable regardless of tmux version.
  local worker_panes=()
  local P_COL2_TOP="$P_COL2"
  worker_panes+=("$P_COL2_TOP")
  title_pane "$P_COL2_TOP" "WORKER: ${WORKER_REPOS[0]}"

  for (( i=1; i<num_workers; i++ )); do
    local new_pane
    new_pane=$(tmux split-window -v -t "$P_COL2_TOP" -l "$worker_h" \
      -c "$REPOS_DIR" -P -F "#{pane_id}")
    # Move new pane to bottom so order is preserved
    tmux swap-pane -s "$new_pane" -t "$P_COL2_TOP" -d 2>/dev/null || true
    # After swap, the bottom pane is the one we just created — re-query
    # Actually: just track by appending and re-title correctly
    title_pane "$new_pane" "WORKER: ${WORKER_REPOS[$i]}"
    worker_panes+=("$new_pane")
  done

  log "Worker panes: ${worker_panes[*]}"

  # ── Step 4: COL3 → APPROVER (top) + CRITIC (bottom) ─────────────
  local P_APPROVER="$P_COL3"
  local P_CRITIC
  P_CRITIC=$(tmux split-window -v -t "$P_COL3" -l "$critic_h" \
    -c "$REPOS_DIR" -P -F "#{pane_id}")

  title_pane "$P_APPROVER" "APPROVER"
  title_pane "$P_CRITIC"   "CRITIC"

  # ── Step 5: Pane banners and working directories ──────────────────
  # Supervisor, Approver, Critic, Merger → workflow repo (scripts + DB)
  send_to "$P_SUPERVISOR" "cd '$WORKFLOW_DIR'"
  send_to "$P_MERGER"     "cd '$WORKFLOW_DIR'"
  send_to "$P_APPROVER"   "cd '$WORKFLOW_DIR'"
  send_to "$P_CRITIC"     "cd '$WORKFLOW_DIR'"

  banner "$P_SUPERVISOR" "SUPERVISOR"
  banner "$P_MERGER"     "MERGER"
  banner "$P_APPROVER"   "APPROVER"
  banner "$P_CRITIC"     "CRITIC"

  # Workers → their respective project repos
  for (( i=0; i<num_workers; i++ )); do
    local repo="${WORKER_REPOS[$i]}"
    local repo_path="$REPOS_DIR/$repo"
    local pane="${worker_panes[$i]}"
    if [[ -d "$repo_path" ]]; then
      send_to "$pane" "cd '$repo_path'"
      banner "$pane" "WORKER: $repo"
    else
      banner "$pane" "WORKER: $repo [NOT FOUND]"
      warn "Repo not found: $repo_path"
    fi
  done

  # ── Step 6: Pane border titles ────────────────────────────────────
  tmux set-option -t "$SESSION" pane-border-status top
  tmux set-option -t "$SESSION" pane-border-format " #{pane_title} "
  tmux set-option -t "$SESSION" pane-active-border-style "fg=colour39,bold"
  tmux set-option -t "$SESSION" pane-border-style "fg=colour240"

  # ── Step 7: Status bar ────────────────────────────────────────────
  tmux set-option -t "$SESSION" status on
  tmux set-option -t "$SESSION" status-style "bg=colour235,fg=colour250"
  tmux set-option -t "$SESSION" status-left "#[bold,fg=colour39] AIRL Agents #[nobold]"
  tmux set-option -t "$SESSION" status-right " #[fg=colour240]%H:%M  %Y-%m-%d "
  tmux set-option -t "$SESSION" status-left-length 20

  # ── Step 8: Initialize database if needed ──────────────────────────
  if [[ ! -f "$WORKFLOW_DIR/db/workflow.db" ]]; then
    log "Initializing workflow database..."
    bash "$WORKFLOW_DIR/scripts/init-db.sh"
  fi

  # ── Step 9: Launch Claude Code agents ─────────────────────────────
  # Uses --append-system-prompt-file to inject role instructions and
  # --name to label each session for /resume identification.
  # --add-dir gives Workers access to workflow scripts from their repo.
  local AGENT_DIR="$WORKFLOW_DIR/agents"
  local LAUNCH_DELAY=2  # seconds between launches

  log "Launching agents..."

  # Wait for shells to be ready (banners finish printing)
  sleep 2

  send_to "$P_SUPERVISOR" "claude --append-system-prompt-file '$AGENT_DIR/supervisor.md' --name 'supervisor:workflow:01'"
  sleep "$LAUNCH_DELAY"

  send_to "$P_APPROVER" "claude --append-system-prompt-file '$AGENT_DIR/approver.md' --name 'approver:workflow:01'"
  sleep "$LAUNCH_DELAY"

  send_to "$P_CRITIC" "claude --append-system-prompt-file '$AGENT_DIR/critic.md' --name 'critic:workflow:01'"
  sleep "$LAUNCH_DELAY"

  send_to "$P_MERGER" "claude --append-system-prompt-file '$AGENT_DIR/merger.md' --name 'merger:workflow:01'"
  sleep "$LAUNCH_DELAY"

  # Launch Workers — each in its project repo with --add-dir for workflow access
  for (( i=0; i<num_workers; i++ )); do
    local repo="${WORKER_REPOS[$i]}"
    local repo_path="$REPOS_DIR/$repo"
    local pane="${worker_panes[$i]}"
    local worker_name="worker:${repo,,}:01"
    if [[ -d "$repo_path" ]]; then
      send_to "$pane" "claude --append-system-prompt-file '$AGENT_DIR/worker.md' --add-dir '$WORKFLOW_DIR' --name '$worker_name'"
      sleep "$LAUNCH_DELAY"
    fi
  done

  # ── Step 10: Focus supervisor ─────────────────────────────────────
  tmux select-pane -t "$P_SUPERVISOR"

  log ""
  log "Layout complete. $(tmux list-panes -t "$SESSION:$WINDOW" | wc -l) panes created."
  log "All agents launched. Supervisor pane is focused."
  log ""
}

# -----------------------------------------------------------------------------
# Entrypoint
# -----------------------------------------------------------------------------

require_tmux

case "${1:-}" in
  attach)
    if session_exists; then
      log "Attaching to existing session: $SESSION"
      exec tmux attach-session -t "$SESSION"
    else
      echo "No session '$SESSION' found. Run without arguments to create it."
      exit 1
    fi
    ;;
  kill)
    if session_exists; then
      tmux kill-session -t "$SESSION"
      log "Session '$SESSION' killed."
    else
      echo "No session '$SESSION' found."
    fi
    ;;
  status)
    print_status
    ;;
  "")
    if session_exists; then
      warn "Session '$SESSION' already exists."
      echo ""
      echo "  Options:"
      echo "    $0 attach   — attach to existing session"
      echo "    $0 kill     — kill and recreate"
      echo "    $0 status   — show pane layout"
      echo ""
      read -rp "  Kill and recreate? [y/N] " confirm
      if [[ "${confirm,,}" == "y" ]]; then
        tmux kill-session -t "$SESSION"
        build_layout
        exec tmux attach-session -t "$SESSION"
      fi
    else
      build_layout
      exec tmux attach-session -t "$SESSION"
    fi
    ;;
  *)
    echo "Usage: $0 [attach|kill|status]"
    exit 1
    ;;
esac
