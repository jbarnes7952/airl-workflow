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
    # Poll GitHub for new intake issues and comment approvals (no-op if AIRL_GH_INTAKE_REPO unset)
    bash "$SCRIPT_DIR/gh-poll.sh" 2>/dev/null || true

    # Check GitHub CI for new failures and queue fix issues (exits cleanly if gh unavailable)
    bash "$SCRIPT_DIR/ci-watch.sh" 2>/dev/null || true

    result=$(bash "$SCRIPT_DIR/auto-pickup.sh" 2>/dev/null || echo "IDLE")
    echo "[poll $(date +%H:%M:%S)] $result"

    if [[ "$result" == CLAIMED* ]]; then
        IFS=' ' read -r _ ISSUE_REF PROJECT WORKER_ID <<< "$result"
        echo "[poll] Claimed $ISSUE_REF for $PROJECT — spawning director session"
        AIRL_AUTOPICKUP_HINT="$ISSUE_REF" bash "$ROOT_DIR/airl-director.sh" &
        DIRECTOR_PID=$!
        echo "[poll] Director started (PID $DIRECTOR_PID) for $ISSUE_REF"
        # Wait for director to finish, then ensure its record is marked idle
        # (belt-and-suspenders: airl-director.sh EXIT trap is the primary mechanism)
        wait "$DIRECTOR_PID" || true
        source "$SCRIPT_DIR/lib/user.sh"
        sqlite3 "$ROOT_DIR/db/workflow.db" \
            "UPDATE agents SET status='idle', updated_at=datetime('now')
             WHERE identity='director:workflow:${AIRL_USER}:01' AND status='active';" 2>/dev/null || true
        echo "[poll] Director session ended, slot freed"
    fi

    $ONCE && break
    sleep "$INTERVAL"
done
