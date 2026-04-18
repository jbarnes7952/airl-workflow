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

# Launches `claude` for a spawned subagent (Supervisor or Worker).
#
# Visibility:
#   When the launcher is invoked from inside a tmux session ($TMUX set)
#   AND tmux is on PATH, claude is started inside a new detached tmux
#   window. The operator can attach with `tmux attach` and follow the
#   subagent's work in real time. The window name encodes role + issue
#   ref so multiple subagents are distinguishable.
#
#   When tmux isn't available (or the operator opts out by setting
#   ATC_SPAWN_TMUX=0), claude is exec'd directly — same behavior as
#   before this helper existed.
#
# Cleanup:
#   The ephemeral MCP config dir lives under /tmp; this function moves
#   the rm into the inner shell so it fires when claude exits, not when
#   the outer launcher returns (which is immediate under tmux).
#
# Args: <window_label> <mcp_cfg_path> <prompt_file>
atc_exec_claude() {
    local window_label="$1"
    local mcp_cfg="$2"
    local prompt_file="$3"

    local prompt_content
    prompt_content="$(cat "$prompt_file")"

    if [ "${ATC_SPAWN_TMUX:-1}" = "1" ] \
        && [ -n "${TMUX:-}" ] \
        && command -v tmux >/dev/null 2>&1; then

        # Window name capped at 30 chars for tmux's status line.
        local window_name="${window_label:0:30}"
        local mcp_dir
        mcp_dir="$(dirname "$mcp_cfg")"

        # Inner script handles its own MCP-cfg cleanup so the outer
        # launcher can detach (trap removed below).
        local inner
        inner="$(mktemp -t spawn-inner.XXXXXX.sh)"
        cat >"$inner" <<EOF
#!/usr/bin/env bash
set -euo pipefail
trap 'rm -rf "$mcp_dir" "$inner"' EXIT INT TERM
exec claude \\
    --mcp-config "$mcp_cfg" \\
    --allowedTools "$ATC_CLAUDE_ALLOWED_TOOLS" \\
    -p "\$(cat "$prompt_file")"
EOF
        chmod +x "$inner"

        # Detach the outer trap so it doesn't rm the MCP cfg before
        # tmux's child has read it.
        trap - EXIT INT TERM
        exec tmux new-window -d -n "$window_name" "$inner"
    fi

    exec claude \
        --mcp-config "$mcp_cfg" \
        --allowedTools "$ATC_CLAUDE_ALLOWED_TOOLS" \
        -p "$prompt_content"
}
