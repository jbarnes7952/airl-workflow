#!/usr/bin/env bash
# start-overseer.sh — launch a Claude Code session as the Overseer for
# airl-workflow v2.
#
# MCP config is generated per-session into a tmpdir and passed via
# --mcp-config + --strict-mcp-config; no user-scope `claude mcp add` is
# required. The overseer bearer is sourced from:
#   1. $ATC_OVERSEER_TOKEN env var, OR
#   2. ${AIRL_TOKENS_DIR:-$HOME/.config/airl/tokens}/overseer (mode 600)
#
# The overseer token is minted on the NAS via:
#
#   ssh jbarnes@${NAS_HOST} bash ${NAS_ATC_TOKENS_FILE%/*}/../add-user.sh \
#     --role overseer <username>
# (NAS_HOST and path configured in config/config.yaml)
#
# Usage:
#   bash scripts/start-overseer.sh

set -euo pipefail

: "${AIRL_USER:=$(whoami)}"
: "${AIRL_HOST:=$(hostname -s)}"
export AIRL_USER AIRL_HOST

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/.." && pwd)"
PROMPT_FILE="${REPO}/prompts/start-overseer.md"

if [[ ! -f "$PROMPT_FILE" ]]; then
    echo "start-overseer: missing ${PROMPT_FILE}" >&2
    exit 1
fi

if ! command -v claude >/dev/null 2>&1; then
    echo "start-overseer: 'claude' CLI not on PATH" >&2
    exit 1
fi

# Load atc_resolve_role_token and atc_write_mcp_config
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/spawn-common.sh"

# Resolve overseer bearer and write ephemeral MCP config. Fail fast if missing.
OVERSEER_TOKEN="$(atc_resolve_role_token overseer)"
MCP_CFG="$(atc_write_mcp_config "$OVERSEER_TOKEN" atc-overseer)"
unset OVERSEER_TOKEN
MCP_CFG_DIR="$(dirname "$MCP_CFG")"

# Cleanup on exit (crash or clean): wipe MCP tmpdir.
trap 'rm -rf "$MCP_CFG_DIR"' EXIT

cd "$REPO"

# ATC_ROLE ensures the Stop hook (post-agent-report-usage.sh) resolves
# the overseer bearer rather than falling through to the director token.
export ATC_ROLE=overseer

echo "start-overseer: AIRL_USER=${AIRL_USER} AIRL_HOST=${AIRL_HOST}"
echo "start-overseer: MCP config: $MCP_CFG (ephemeral)"
echo "start-overseer: launching Claude session with prompt ${PROMPT_FILE#${REPO}/}"

# No `exec` — we want the EXIT trap to fire so the tmpdir is removed.
claude \
    --mcp-config "$MCP_CFG" \
    --strict-mcp-config \
    --allowedTools "Bash(*) Edit Read Write Glob Grep Agent mcp__atc-overseer__*" \
    --name "overseer:${AIRL_USER}" \
    "Read prompts/start-overseer.md and follow it."
