#!/usr/bin/env bash
# tmux pane-exited hook — unregister dead agent + rebalance surviving panes.
#
# Installed globally by session-start-v2-enforce.sh when running inside tmux.
# Fires whenever any pane dies, regardless of cause (including SIGKILL).
#
# Args: <pane_title> <window_id> <pane_id> <session_id>
#
# Pane identity is looked up from /tmp/atc-pane-identity-<session>-<pane_id>
# written at spawn time by spawn-common.sh.

set -uo pipefail

PANE_TITLE="${1:-}"
WINDOW_ID="${2:-}"
PANE_ID="${3:-}"
SESSION_ID="${4:-}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ATC_CALL="$SCRIPT_DIR/../lib/atc-call.py"

# ─── Unregister the dead agent ───────────────────────────────────────────────

identity_file="/tmp/atc-pane-identity-${SESSION_ID}-${PANE_ID}"
if [ -f "$identity_file" ]; then
    IDENTITY="$(cat "$identity_file" 2>/dev/null || echo "")"
    rm -f "$identity_file"

    if [ -n "$IDENTITY" ]; then
        case "$PANE_TITLE" in
            sup:*)
                python3 "$ATC_CALL" unregister_supervisor \
                    --identity "$IDENTITY" 2>/dev/null || true
                ;;
            wk:*)
                python3 "$ATC_CALL" unregister_worker \
                    --identity "$IDENTITY" 2>/dev/null || true
                ;;
        esac
    fi
fi

# ─── Rebalance surviving panes in the same window ────────────────────────────

if [ -n "$WINDOW_ID" ] && command -v tmux >/dev/null 2>&1; then
    tmux select-layout -t "$WINDOW_ID" main-vertical 2>/dev/null || true
fi
