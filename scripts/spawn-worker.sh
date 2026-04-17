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

PROMPT_CONTENT="$(cat "$PROMPT_FILE")"

exec claude \
    --mcp-config "$MCP_CFG" \
    --allowedTools "$ATC_CLAUDE_ALLOWED_TOOLS" \
    -p "$PROMPT_CONTENT"
