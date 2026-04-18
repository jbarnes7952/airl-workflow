#!/bin/bash
# start-overseer.sh — launch a Claude Code session as the Overseer for
# airl-workflow v2.
#
# Requires the `atc-overseer` MCP entry to already be configured at user
# scope (one-time setup):
#
#   claude mcp add atc-overseer --transport sse -s user \
#     http://192.168.0.135:8765/sse \
#     -H "Authorization: Bearer <overseer-token>"
#
# The overseer token is minted on the NAS via:
#
#   ssh jbarnes@192.168.0.135 bash /volume1/docker/atc/add-user.sh \
#     --role overseer <username>
#
# Usage:
#   bash scripts/start-overseer.sh

set -euo pipefail

: "${AIRL_USER:=$(whoami)}"
: "${AIRL_HOST:=$(hostname -s)}"
export AIRL_USER AIRL_HOST

REPO="$(cd "$(dirname "$0")/.." && pwd)"
PROMPT_FILE="${REPO}/prompts/start-overseer.md"

if [[ ! -f "$PROMPT_FILE" ]]; then
    echo "start-overseer: missing ${PROMPT_FILE}" >&2
    exit 1
fi

if ! command -v claude >/dev/null 2>&1; then
    echo "start-overseer: 'claude' CLI not on PATH" >&2
    exit 1
fi

if ! claude mcp list 2>&1 | grep -q '^atc-overseer:'; then
    cat >&2 <<EOF
start-overseer: 'atc-overseer' MCP entry not found.

Register it once with:

  claude mcp add atc-overseer --transport sse -s user \\
    http://192.168.0.135:8765/sse \\
    -H "Authorization: Bearer <overseer-token>"

Then re-run this script.
EOF
    exit 2
fi

cd "$REPO"

echo "start-overseer: AIRL_USER=${AIRL_USER} AIRL_HOST=${AIRL_HOST}"
echo "start-overseer: launching Claude session with prompt ${PROMPT_FILE#${REPO}/}"

exec claude "Read prompts/start-overseer.md and follow it."
