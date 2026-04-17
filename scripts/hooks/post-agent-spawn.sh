#!/usr/bin/env bash
# Claude Code PostToolUse hook: auto-register supervisor agents in the workflow DB.
#
# Fires after every Agent tool call. Extracts the agent name and team_name from
# tool_input JSON. If name starts with "supervisor-", registers it in agents table.
#
# This is a safety net — the Director should also call register-supervisor.sh
# explicitly after each spawn. This hook catches any that slip through.
#
# Receives tool input+output JSON on stdin.
# Exit 0 always (this hook registers, it never blocks).

set -euo pipefail

INPUT="$(cat)"

# Extract tool_name — only process Agent tool calls
TOOL_NAME="$(echo "$INPUT" | python3 -c "
import sys, json
d = json.load(sys.stdin)
print(d.get('tool_name', ''))
" 2>/dev/null || echo "")"

if [[ "$TOOL_NAME" != "Agent" ]]; then
    exit 0
fi

# Extract agent name from tool_input
AGENT_NAME="$(echo "$INPUT" | python3 -c "
import sys, json
d = json.load(sys.stdin)
ti = d.get('tool_input', {})
print(ti.get('name', ''))
" 2>/dev/null || echo "")"

if [[ -z "$AGENT_NAME" ]]; then
    exit 0
fi

# Only register supervisor-*, worker-*, researcher-*, and te-* agents
if [[ "$AGENT_NAME" != supervisor-* && "$AGENT_NAME" != worker-* && \
      "$AGENT_NAME" != researcher-* && "$AGENT_NAME" != te-* ]]; then
    exit 0
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# ── Infer project from agent name ────────────────────────────────────────────
PROJECT=""
case "$AGENT_NAME" in
    supervisor-airl-*|worker-airl-*)                PROJECT="AIRL" ;;
    supervisor-castle-*|worker-castle-*)            PROJECT="AIRL_castle" ;;
    supervisor-airvault-*|worker-airvault-*)        PROJECT="AirVault" ;;
    supervisor-airtools-*|worker-airtools-*)        PROJECT="airtools" ;;
    supervisor-cairli-*|worker-cairli-*)            PROJECT="CairLI" ;;
    supervisor-airline-*|worker-airline-*)          PROJECT="airline" ;;
    supervisor-airtraffic-*|worker-airtraffic-*)    PROJECT="AirTraffic" ;;
    supervisor-airlog-*|worker-airlog-*)            PROJECT="AirLog" ;;
    supervisor-aireql-*|worker-aireql-*)            PROJECT="AIReqL" ;;
    supervisor-airlos-*|worker-airlos-*)            PROJECT="AIRLOS" ;;
    supervisor-canopy-*|worker-canopy-*)            PROJECT="canopy" ;;
    supervisor-airmux-*|worker-airmux-*)            PROJECT="AirMux" ;;
    supervisor-kafka-*|worker-kafka-*)              PROJECT="AIRL_castle" ;;
    supervisor-workflow-*|worker-workflow-*)        PROJECT="airl-workflow" ;;
    supervisor-airseal|supervisor-airseal-*|worker-airseal-*)   PROJECT="AirSeal" ;;
    supervisor-airhangar|supervisor-airhangar-*|worker-airhangar-*) PROJECT="AirHangar" ;;
    supervisor-airdb|supervisor-airdb-*|worker-airdb-*)         PROJECT="AirDB" ;;
    supervisor-airpost|supervisor-airpost-*|worker-airpost-*)   PROJECT="AirPost" ;;
    supervisor-airgate|supervisor-airgate-*|worker-airgate-*)   PROJECT="AirGate" ;;
    supervisor-airflux|supervisor-airflux-*|worker-airflux-*)   PROJECT="AirFlux" ;;
    supervisor-platy-*|worker-platy-*)              PROJECT="platy-airl" ;;
    supervisor-airqueue-*|worker-airqueue-*)        PROJECT="platy-airl" ;;
    # Phase-named workers: infer from SESSION_SUPERVISOR_ID project or team context
    worker-dialect|worker-spellcheck|worker-dedup|worker-split|worker-migrate) PROJECT="AirVault" ;;
    worker-config|worker-convo|worker-hooks|worker-onboarding)                 PROJECT="AirVault" ;;
    worker-interface|worker-cli|worker-mcp|worker-wiring|worker-docs)          PROJECT="AirVault" ;;
    worker-sigv4|worker-s3-client|worker-presign)                              PROJECT="AirHangar" ;;
    worker-base64url|worker-jwt-sign|worker-jwt-verify)                        PROJECT="AirSeal" ;;
    worker-pgvector|worker-vector-encode|worker-oid-resolve)                   PROJECT="AirDB" ;;
    worker-smtp-proto|worker-mime|worker-smtp-api|worker-smtp-tests)           PROJECT="AirPost" ;;
    *)                                              PROJECT="" ;;
esac

if [[ "$AGENT_NAME" == supervisor-* ]]; then
    REGISTER="$SCRIPT_DIR/../register-supervisor.sh"
    if [[ ! -f "$REGISTER" ]]; then
        echo "[post-agent-spawn] WARNING: register-supervisor.sh not found" >&2
        exit 0
    fi
    PARENT="${DIRECTOR_ID:-}"
    bash "$REGISTER" "$AGENT_NAME" "$PARENT" "$PROJECT" 2>/dev/null && \
        echo "[post-agent-spawn] Registered supervisor: $AGENT_NAME (project=${PROJECT:-none}, parent=${PARENT:-none})" || \
        echo "[post-agent-spawn] WARNING: failed to register supervisor $AGENT_NAME" >&2

    # Mac-only: relocate the supervisor's tmux pane into the dedicated `supervisors`
    # session so the Director's session stays uncluttered. No-op off-Mac.
    if [[ "$(hostname -s 2>/dev/null)" == "Mac" ]]; then
        TEAM_NAME="$(echo "$INPUT" | python3 -c "
import sys, json
d = json.load(sys.stdin)
print(d.get('tool_input', {}).get('team_name', ''))
" 2>/dev/null || echo "")"
        if [[ -n "$TEAM_NAME" ]]; then
            bash "$SCRIPT_DIR/relocate-supervisor-pane.sh" "$TEAM_NAME" "$AGENT_NAME" >/dev/null 2>&1 || true
        fi
    fi

elif [[ "$AGENT_NAME" == researcher-* ]]; then
    REGISTER="$SCRIPT_DIR/../register-researcher.sh"
    if [[ ! -f "$REGISTER" ]]; then
        echo "[post-agent-spawn] WARNING: register-researcher.sh not found" >&2
        exit 0
    fi
    PARENT="${DIRECTOR_ID:-}"
    bash "$REGISTER" "$AGENT_NAME" "$PARENT" 2>/dev/null && \
        echo "[post-agent-spawn] Registered researcher: $AGENT_NAME (parent=${PARENT:-none})" || \
        echo "[post-agent-spawn] WARNING: failed to register researcher $AGENT_NAME" >&2

elif [[ "$AGENT_NAME" == te-* ]]; then
    REGISTER="$SCRIPT_DIR/../register-test-enforcer.sh"
    if [[ ! -f "$REGISTER" ]]; then
        echo "[post-agent-spawn] WARNING: register-test-enforcer.sh not found" >&2
        exit 0
    fi
    # Infer project from te-{project}-{issue-ref} naming (second dash-segment)
    TE_PROJECT="$(echo "$AGENT_NAME" | cut -d- -f2)"
    PARENT="${SESSION_SUPERVISOR_ID:-${DIRECTOR_ID:-}}"
    bash "$REGISTER" "$AGENT_NAME" "$PARENT" "$TE_PROJECT" 2>/dev/null && \
        echo "[post-agent-spawn] Registered test-enforcer: $AGENT_NAME (project=${TE_PROJECT:-none}, parent=${PARENT:-none})" || \
        echo "[post-agent-spawn] WARNING: failed to register test-enforcer $AGENT_NAME" >&2

else
    # worker-* : parent is the spawning supervisor's dashboard name.
    # SESSION_SUPERVISOR_ID must be exported by supervisors at session start
    # (e.g. export SESSION_SUPERVISOR_ID="supervisor-airl"). It is process-local
    # and safe for concurrent supervisors. register-worker.sh will further
    # resolve canonical formats to dashboard names via DB lookup.
    REGISTER="$SCRIPT_DIR/../register-worker.sh"
    if [[ ! -f "$REGISTER" ]]; then
        echo "[post-agent-spawn] WARNING: register-worker.sh not found" >&2
        exit 0
    fi
    PARENT="${SESSION_SUPERVISOR_ID:-${DIRECTOR_ID:-}}"
    bash "$REGISTER" "$AGENT_NAME" "$PARENT" "$PROJECT" 2>/dev/null && \
        echo "[post-agent-spawn] Registered worker: $AGENT_NAME (project=${PROJECT:-none}, parent=${PARENT:-none})" || \
        echo "[post-agent-spawn] WARNING: failed to register worker $AGENT_NAME" >&2
fi

exit 0
