#!/usr/bin/env bash
# =============================================================================
# AIRL Director — Single-session workflow orchestrator (ephemeral MCP)
# =============================================================================
#
# Launches one Claude Code session as the Director. Workers, Critics, and
# Mergers are spawned as ephemeral subagents on demand.
#
# MCP config is generated per-session into a tmpdir and passed via
# --mcp-config + --strict-mcp-config, so no user-scope `claude mcp add` is
# required. The bearer token is sourced from:
#   1. $ATC_DIRECTOR_TOKEN env var, OR
#   2. ${AIRL_TOKENS_DIR:-$HOME/.config/airl/tokens}/director (mode 600)
#
# Usage:
#   ./airl-director.sh          — init DB, launch Director
#   ./airl-director.sh --help   — show usage
#
# Requirements:
#   claude CLI installed and authenticated
#   python3 on PATH (used by the MCP config emitter)
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

case "${1:-}" in
  --help|-h)
    echo "Usage: ./airl-director.sh"
    echo ""
    echo "Launches the AIRL Director — a single Claude Code session that"
    echo "orchestrates all workflow operations. Workers are spawned as"
    echo "subagents on demand."
    echo ""
    echo "The Director handles: spec intake, issue dispatch, code review,"
    echo "merge operations, and cross-repo dependency tracking."
    echo ""
    echo "Bearer token sources (first match wins):"
    echo "  ATC_DIRECTOR_TOKEN env var"
    echo "  \${AIRL_TOKENS_DIR:-\$HOME/.config/airl/tokens}/director"
    exit 0
    ;;
esac

# Resolve user identity
export AIRL_USER="${AIRL_USER:-$(whoami)}"

# Load atc_resolve_role_token and atc_write_mcp_config
# shellcheck disable=SC1091
source "$SCRIPT_DIR/scripts/lib/spawn-common.sh"

# Resolve director bearer and write ephemeral MCP config. Fail fast if missing.
DIRECTOR_TOKEN="$(atc_resolve_role_token director)"
MCP_CFG="$(atc_write_mcp_config "$DIRECTOR_TOKEN" atc)"
unset DIRECTOR_TOKEN
MCP_CFG_DIR="$(dirname "$MCP_CFG")"

# Initialize database if needed
if [[ ! -f "$SCRIPT_DIR/db/workflow.db" ]]; then
  echo "Initializing workflow database..."
  bash "$SCRIPT_DIR/scripts/init-db.sh"
fi

echo "Launching AIRL Director..."
echo "  Agent definition: agents/director.md"
echo "  Database: db/workflow.db"
echo "  User: $AIRL_USER"
echo "  MCP config: $MCP_CFG (ephemeral)"
echo ""

# Surface any pre-claimed issue hint from the poll loop
if [[ -n "${AIRL_AUTOPICKUP_HINT:-}" ]]; then
    echo "[director] Auto-pickup hint: issue $AIRL_AUTOPICKUP_HINT is pre-claimed and ready"
    export AIRL_AUTOPICKUP_HINT
fi

# Register this session as active
DIRECTOR_ID="director:workflow:${AIRL_USER}:01"
export DIRECTOR_ID
bash "$SCRIPT_DIR/scripts/register-director.sh" "$DIRECTOR_ID"

# Background heartbeat — updates heartbeat_at every 30s while session is alive
(while true; do
    sleep 30
    sqlite3 "$SCRIPT_DIR/db/workflow.db" \
        "UPDATE agents SET heartbeat_at=datetime('now'), updated_at=datetime('now')
         WHERE identity='$DIRECTOR_ID' AND status='active';" 2>/dev/null || true
done) &
HB_PID=$!

# Cleanup on exit (crash or clean): kill heartbeat, mark director idle, wipe MCP tmpdir.
_director_cleanup() {
    kill "$HB_PID" 2>/dev/null || true
    bash "$SCRIPT_DIR/scripts/unregister-director.sh" "$DIRECTOR_ID" 2>/dev/null || true
    rm -rf "$MCP_CFG_DIR"
}
trap _director_cleanup EXIT

# Launch director (no exec so the EXIT trap fires when claude exits)
claude --permission-mode auto \
  --mcp-config "$MCP_CFG" \
  --strict-mcp-config \
  --allowedTools "$ATC_CLAUDE_ALLOWED_TOOLS" \
  --append-system-prompt-file "$SCRIPT_DIR/agents/director.md" \
  --name "director:workflow:${AIRL_USER}"
