#!/usr/bin/env bash
# Stop hook — mark this agent's DB row as idle on clean exit.
#
# Best-effort: failures are silently ignored. The EXIT trap in spawn-common.sh
# and the tmux pane-exited hook (pane-exited-cleanup.sh) catch crashes where
# this hook can't fire.

[ -n "${AIRL_AGENT_ROLE:-}" ] || exit 0
[ -n "${AIRL_AGENT_IDENTITY:-}" ] || exit 0

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ATC_CALL="$SCRIPT_DIR/../lib/atc-call.py"

python3 "$ATC_CALL" "unregister_${AIRL_AGENT_ROLE}" \
    --identity "$AIRL_AGENT_IDENTITY" \
    2>/dev/null || true
