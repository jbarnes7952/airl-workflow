#!/usr/bin/env bash
# SessionStart hook — flip this agent's DB row from 'provisioning' to 'active'.
#
# Called by Claude Code's SessionStart hook for every session. The role check
# makes this a no-op for Directors (they use the Director startup protocol).
# Fails silently so a registration hiccup doesn't block the session.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ATC_CALL="$SCRIPT_DIR/../lib/atc-call.py"

case "${AIRL_AGENT_ROLE:-}" in
    supervisor)
        python3 "$ATC_CALL" register_supervisor_self \
            --project "$AIRL_AGENT_PROJECT" \
            2>/dev/null || true
        ;;
    worker)
        python3 "$ATC_CALL" register_worker_self \
            --project "$AIRL_AGENT_PROJECT" \
            --issue_ref "$AIRL_AGENT_ISSUE_REF" \
            --chunk_id "${AIRL_AGENT_CHUNK_ID:-0}" \
            2>/dev/null || true
        ;;
    researcher)
        python3 "$ATC_CALL" register_researcher_self \
            2>/dev/null || true
        ;;
    *)
        exit 0
        ;;
esac
