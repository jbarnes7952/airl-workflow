#!/usr/bin/env bash
# Spawn a Supervisor subprocess with its own ATC bearer token.
#
# Usage:
#   scripts/spawn-supervisor.sh <supervisor_identity> <project> <issue_ref> <prompt_file>
#
# Required env:
#   DIRECTOR_ID        — identity of the parent Director (diagnostic only)
#   ATC_CHILD_TOKEN    — bearer token minted by the Director via
#                        mcp__atc__mint_child_token for this Supervisor
#
# The Director mints the token (it has director-scoped MCP access) and
# exports ATC_CHILD_TOKEN before invoking this script. Token is never
# passed as an argv, so it won't leak into `ps` or shell history.

set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/spawn-common.sh
. "$HERE/lib/spawn-common.sh"

if [ "$#" -ne 4 ]; then
    atc_die "usage: $0 <supervisor_identity> <project> <issue_ref> <prompt_file>"
fi

SUP_IDENTITY="$1"
PROJECT="$2"
ISSUE_REF="$3"
PROMPT_FILE="$4"

atc_require_env DIRECTOR_ID ATC_CHILD_TOKEN

case "$SUP_IDENTITY" in
    supervisor:*) ;;
    *) atc_die "identity must start with 'supervisor:', got $SUP_IDENTITY" ;;
esac

if [ ! -r "$PROMPT_FILE" ]; then
    atc_die "prompt file not readable: $PROMPT_FILE"
fi

MCP_CFG="$(atc_write_mcp_config "$ATC_CHILD_TOKEN")"
# Absolute path already; confirm for defense-in-depth.
case "$MCP_CFG" in
    /*) ;;
    *) atc_die "mcp config path not absolute: $MCP_CFG" ;;
esac

cleanup() {
    rm -rf "$(dirname "$MCP_CFG")"
}
trap cleanup EXIT INT TERM

# Capture the Director's pane ID before we split so new Supervisor panes
# always target the Director's pane (not the most-recently-active pane).
export ATC_DIRECTOR_PANE="${TMUX_PANE:-}"

# Export agent identity vars so the inner shell bakes them into its
# EXIT trap and SessionStart hook can flip the row provisioning → active.
export AIRL_AGENT_ROLE="supervisor"
export AIRL_AGENT_IDENTITY="$SUP_IDENTITY"
export AIRL_AGENT_PROJECT="$PROJECT"

atc_exec_claude "sup:${PROJECT}:${ISSUE_REF##*-}" "$MCP_CFG" "$PROMPT_FILE"
