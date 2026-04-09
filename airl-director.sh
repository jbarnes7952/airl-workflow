#!/usr/bin/env bash
# =============================================================================
# AIRL Director — Single-session workflow orchestrator
# =============================================================================
#
# Launches one Claude Code session as the Director. Workers, Critics, and
# Mergers are spawned as ephemeral subagents on demand.
#
# Usage:
#   ./airl-director.sh          — init DB, launch Director
#   ./airl-director.sh --help   — show usage
#
# Requirements:
#   claude CLI installed and authenticated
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
    exit 0
    ;;
esac

# Resolve user identity
export AIRL_USER="${AIRL_USER:-$(whoami)}"

# Initialize database if needed
if [[ ! -f "$SCRIPT_DIR/db/workflow.db" ]]; then
  echo "Initializing workflow database..."
  bash "$SCRIPT_DIR/scripts/init-db.sh"
fi

echo "Launching AIRL Director..."
echo "  Agent definition: agents/director.md"
echo "  Database: db/workflow.db"
echo "  User: $AIRL_USER"
echo ""

# Surface any pre-claimed issue hint from the poll loop
if [[ -n "${AIRL_AUTOPICKUP_HINT:-}" ]]; then
    echo "[director] Auto-pickup hint: issue $AIRL_AUTOPICKUP_HINT is pre-claimed and ready"
    export AIRL_AUTOPICKUP_HINT
fi

exec claude --permission-mode auto \
  --allowedTools "Bash(*) Edit Read Write Glob Grep Agent" \
  --append-system-prompt-file "$SCRIPT_DIR/agents/director.md" \
  --name "director:workflow:${AIRL_USER}"
