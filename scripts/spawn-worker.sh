#!/usr/bin/env bash
# Spawn a Worker subprocess with its own ATC bearer token.
#
# Usage:
#   scripts/spawn-worker.sh <worker_identity> <project> <issue_ref> <prompt_file>
#
# Required env:
#   SUPERVISOR_ID      — identity of the parent Supervisor (diagnostic only)
#   ATC_CHILD_TOKEN    — bearer token minted by the Supervisor via
#                        mcp__atc__mint_child_token for this Worker

set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/spawn-common.sh
. "$HERE/lib/spawn-common.sh"

if [ "$#" -ne 4 ]; then
    atc_die "usage: $0 <worker_identity> <project> <issue_ref> <prompt_file>"
fi

WK_IDENTITY="$1"
PROJECT="$2"
ISSUE_REF="$3"
PROMPT_FILE="$4"

atc_require_env SUPERVISOR_ID ATC_CHILD_TOKEN

case "$WK_IDENTITY" in
    worker:*) ;;
    *) atc_die "identity must start with 'worker:', got $WK_IDENTITY" ;;
esac

if [ ! -r "$PROMPT_FILE" ]; then
    atc_die "prompt file not readable: $PROMPT_FILE"
fi

MCP_CFG="$(atc_write_mcp_config "$ATC_CHILD_TOKEN")"
case "$MCP_CFG" in
    /*) ;;
    *) atc_die "mcp config path not absolute: $MCP_CFG" ;;
esac

cleanup() {
    rm -rf "$(dirname "$MCP_CFG")"
}
trap cleanup EXIT INT TERM

# Export agent identity vars so the inner shell bakes them into its
# EXIT trap and SessionStart hook can flip the row provisioning → active.
export AIRL_AGENT_ROLE="worker"
export AIRL_AGENT_IDENTITY="$WK_IDENTITY"
export AIRL_AGENT_PROJECT="$PROJECT"
export AIRL_AGENT_ISSUE_REF="$ISSUE_REF"
export AIRL_AGENT_CHUNK_ID="${CHUNK_ID:-0}"

atc_exec_claude "wk:${PROJECT}:${ISSUE_REF##*-}" "$MCP_CFG" "$PROMPT_FILE"
