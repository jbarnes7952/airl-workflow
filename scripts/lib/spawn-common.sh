#!/usr/bin/env bash
# Shared helpers for spawn-supervisor.sh / spawn-worker.sh.
# Not executable as a script; source it.

# Guard against double-sourcing.
if [ "${_ATC_SPAWN_COMMON_LOADED:-0}" = "1" ]; then return 0; fi
_ATC_SPAWN_COMMON_LOADED=1

set -euo pipefail

: "${ATC_MCP_URL:=http://192.168.0.135:8765/sse}"

atc_die() {
    echo "error: $*" >&2
    exit 2
}

atc_require_env() {
    for var in "$@"; do
        if [ -z "${!var:-}" ]; then
            atc_die "required env var not set: $var"
        fi
    done
}

# Writes an ephemeral MCP config JSON referencing ATC via Bearer token.
# Echoes the absolute path to stdout; caller is responsible for cleanup.
atc_write_mcp_config() {
    local token="$1"
    local tmpdir
    tmpdir="$(mktemp -d -t atc-mcp.XXXXXX)"
    local cfg="$tmpdir/mcp.json"
    # Use python -c for robust JSON emission — no quoting mistakes.
    ATC_MCP_URL="$ATC_MCP_URL" ATC_CHILD_TOKEN_LOCAL="$token" \
        python3 -c '
import json, os, sys
sys.stdout.write(json.dumps({
    "mcpServers": {
        "atc": {
            "type": "sse",
            "url": os.environ["ATC_MCP_URL"],
            "headers": {
                "Authorization": "Bearer " + os.environ["ATC_CHILD_TOKEN_LOCAL"],
            },
        },
    },
}))' > "$cfg"
    chmod 600 "$cfg"
    printf '%s' "$cfg"
}

# Claude allowedTools string used by both launchers.
ATC_CLAUDE_ALLOWED_TOOLS='Bash(*) Edit Read Write Glob Grep Agent mcp__atc__*'
