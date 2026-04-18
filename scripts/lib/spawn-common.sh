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
# Args: <token> [server_name=atc]
# Echoes the absolute path to stdout; caller is responsible for cleanup.
atc_write_mcp_config() {
    local token="$1"
    local server_name="${2:-atc}"
    local tmpdir
    tmpdir="$(mktemp -d -t "atc-mcp-${server_name}.XXXXXX")"
    local cfg="$tmpdir/mcp.json"
    # Use python -c for robust JSON emission — no quoting mistakes.
    ATC_MCP_URL="$ATC_MCP_URL" ATC_TOKEN_LOCAL="$token" ATC_SERVER_NAME="$server_name" \
        python3 -c '
import json, os, sys
sys.stdout.write(json.dumps({
    "mcpServers": {
        os.environ["ATC_SERVER_NAME"]: {
            "type": "sse",
            "url": os.environ["ATC_MCP_URL"],
            "headers": {
                "Authorization": "Bearer " + os.environ["ATC_TOKEN_LOCAL"],
            },
        },
    },
}))' > "$cfg"
    chmod 600 "$cfg"
    printf '%s' "$cfg"
}

# Resolves a role-level ATC bearer (director, overseer) from env or file.
# Looks up ATC_<ROLE>_TOKEN in env, else $AIRL_TOKENS_DIR/<role>
# (default $HOME/.config/airl/tokens/<role>, mode 600).
# Echoes the token on stdout, or prints guidance and returns non-zero.
atc_resolve_role_token() {
    local role="$1"
    local role_upper
    role_upper="$(printf '%s' "$role" | tr '[:lower:]' '[:upper:]')"
    local env_var="ATC_${role_upper}_TOKEN"
    local token="${!env_var-}"
    if [ -n "$token" ]; then
        printf '%s' "$token"
        return 0
    fi
    local tokens_dir="${AIRL_TOKENS_DIR:-$HOME/.config/airl/tokens}"
    local token_file="$tokens_dir/$role"
    if [ -r "$token_file" ]; then
        tr -d '\r\n' <"$token_file"
        return 0
    fi
    cat >&2 <<EOF
error: $env_var not set and $token_file unreadable.

Mint the $role token on the NAS, then either:
  export $env_var=<bearer>
or store it at the tokens path:
  mkdir -p "$tokens_dir" && chmod 700 "$tokens_dir"
  umask 077; printf %s "<bearer>" > "$token_file"
EOF
    return 2
}

# Claude allowedTools string used by both launchers.
ATC_CLAUDE_ALLOWED_TOOLS='Bash(*) Edit Read Write Glob Grep Agent mcp__atc__*'
