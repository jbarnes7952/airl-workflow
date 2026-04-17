#!/usr/bin/env bash
# gh-poll-loop.sh — Background poller for GitHub issue intake.
# Runs gh-poll.sh every GH_POLL_INTERVAL seconds (default: 60).
#
# Usage:
#   bash scripts/gh-poll-loop.sh           # foreground, Ctrl-C to stop
#   bash scripts/gh-poll-loop.sh &         # background
#   GH_POLL_INTERVAL=120 bash scripts/gh-poll-loop.sh
#   bash scripts/gh-poll-loop.sh --once    # single check
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
INTERVAL="${GH_POLL_INTERVAL:-300}"
ONCE=false
[[ "${1:-}" == "--once" ]] && ONCE=true

LOCKFILE="/tmp/.gh-poll-loop-${UID:-$(id -u)}.lock"

# Prevent overlapping poll loops using flock (atomic, kernel-enforced)
exec 9>"$LOCKFILE"
if ! flock -n 9; then
    echo "[gh-poll-loop] Already running (lock held), exiting"
    exit 0
fi
# Lock acquired — write PID for diagnostics (flock holds the real guard)
echo $$ >&9

cleanup() { rm -f "$LOCKFILE"; }
trap cleanup EXIT INT TERM

# Safety: cap total gh processes. If something is already out of control, bail.
MAX_GH_PROCS="${MAX_GH_PROCS:-30}"
_count_gh() { pgrep -cu "$(id -u)" -f 'gh (issue|repo|api)' 2>/dev/null || echo 0; }

echo "[gh-poll-loop] Starting (interval=${INTERVAL}s, PID=$$, max_gh=$MAX_GH_PROCS)"

while true; do
    gh_count=$(_count_gh)
    if [[ "$gh_count" -ge "$MAX_GH_PROCS" ]]; then
        echo "[gh-poll-loop] WARNING: $gh_count gh processes already running (limit $MAX_GH_PROCS), skipping cycle"
    else
        bash "$SCRIPT_DIR/gh-poll.sh" 2>&1 || true
    fi
    $ONCE && break
    sleep "$INTERVAL"
done
