#!/usr/bin/env bash
# director-poll.sh — Background poller for idle directors.
# Checks the issue queue every POLL_INTERVAL seconds (default: 60).
# When work is claimed, starts a fresh airl-director.sh session.
#
# Usage:
#   bash scripts/director-poll.sh           # foreground, Ctrl-C to stop
#   bash scripts/director-poll.sh &         # background
#   POLL_INTERVAL=30 bash scripts/director-poll.sh
#   bash scripts/director-poll.sh --once    # single check (testing)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
INTERVAL="${POLL_INTERVAL:-60}"
ONCE=false
[[ "${1:-}" == "--once" ]] && ONCE=true

echo "[poll] Director poll loop starting (interval=${INTERVAL}s, arch=${AIRL_ARCH:-$(uname -m)})"

while true; do
    result=$(bash "$SCRIPT_DIR/auto-pickup.sh" 2>/dev/null || echo "IDLE")
    echo "[poll $(date +%H:%M:%S)] $result"

    if [[ "$result" == CLAIMED* ]]; then
        IFS=' ' read -r _ ISSUE_REF PROJECT WORKER_ID <<< "$result"
        echo "[poll] Claimed $ISSUE_REF for $PROJECT — spawning director session"
        AIRL_AUTOPICKUP_HINT="$ISSUE_REF" bash "$ROOT_DIR/airl-director.sh" &
        DIRECTOR_PID=$!
        echo "[poll] Director started (PID $DIRECTOR_PID) for $ISSUE_REF"
    fi

    $ONCE && break
    sleep "$INTERVAL"
done
