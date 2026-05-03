#!/usr/bin/env bash
# Shared helpers for spawn-supervisor.sh / spawn-worker.sh.
# Not executable as a script; source it.

# Guard against double-sourcing.
if [ "${_ATC_SPAWN_COMMON_LOADED:-0}" = "1" ]; then return 0; fi
_ATC_SPAWN_COMMON_LOADED=1

set -euo pipefail

# Load central config (no-op if config/config.yaml absent or already loaded).
# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/load-config.sh"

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

_ATC_SPAWN_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ATC_STREAM_PRETTY="$_ATC_SPAWN_LIB_DIR/stream-pretty.py"

# Launches `claude` for a spawned subagent (Supervisor or Worker).
#
# Visibility:
#   When the launcher is invoked from inside a tmux session ($TMUX set)
#   AND tmux is on PATH, claude is started inside a new pane (vertical
#   split, detached from focus) of the operator's *current* tmux window.
#   The operator can immediately see the agent's progress without
#   switching windows. Output is piped through stream-pretty.py which
#   converts the raw stream-json events into human-readable lines so the
#   pane shows actual reasoning + tool calls in real time, not opaque
#   buffered output.
#
#   When tmux isn't available (or the operator opts out by setting
#   ATC_SPAWN_TMUX=0), claude is exec'd directly with -p (no streaming
#   filter) — same behavior as before this helper existed.
#
# Cleanup:
#   The ephemeral MCP config dir lives under /tmp; this function moves
#   the rm into the inner shell so it fires when claude exits, not when
#   the outer launcher returns (which is immediate under tmux).
#
# The inner shell also carries AIRL_AGENT_* env vars (role, identity, project,
# issue_ref, chunk_id) that the SessionStart hook reads to flip the agent's
# DB row from provisioning → active. The EXIT trap calls unregister to clean
# up provisioning rows when Claude fails to boot before SessionStart fires.
#
# Args: <pane_title> <mcp_cfg_path> <prompt_file>
# Env:  AIRL_AGENT_ROLE, AIRL_AGENT_IDENTITY, AIRL_AGENT_PROJECT,
#       AIRL_AGENT_ISSUE_REF, AIRL_AGENT_CHUNK_ID  (set by spawn-supervisor.sh
#       / spawn-worker.sh before calling this function)
atc_exec_claude() {
    local pane_title="$1"
    local mcp_cfg="$2"
    local prompt_file="$3"

    # Capture AIRL_AGENT_* vars at call time so they bake into the heredoc.
    local _agent_role="${AIRL_AGENT_ROLE:-}"
    local _agent_identity="${AIRL_AGENT_IDENTITY:-}"
    local _agent_project="${AIRL_AGENT_PROJECT:-}"
    local _agent_issue_ref="${AIRL_AGENT_ISSUE_REF:-}"
    local _agent_chunk_id="${AIRL_AGENT_CHUNK_ID:-0}"

    if [ "${ATC_SPAWN_TMUX:-1}" = "1" ] \
        && [ -n "${TMUX:-}" ] \
        && command -v tmux >/dev/null 2>&1; then

        local mcp_dir
        mcp_dir="$(dirname "$mcp_cfg")"

        # Inner script handles its own MCP-cfg cleanup so the outer
        # launcher can detach (trap removed below). Output piped through
        # stream-pretty so the pane shows readable progress, not raw
        # JSON. Pane title set via printf escape so tmux's pane-status
        # line names this subagent.
        local inner
        inner="$(mktemp -t spawn-inner.XXXXXX.sh)"
        cat >"$inner" <<EOF
#!/usr/bin/env bash
set -uo pipefail
# EXIT trap: unregister the agent (catches spawn failures before SessionStart),
# then clean up temp files. Values are baked in from the outer shell at write time.
trap '
    python3 "${_ATC_SPAWN_LIB_DIR}/atc-call.py" \\
        "unregister_${_agent_role}" --identity "${_agent_identity}" \\
        2>/dev/null || true
    rm -rf "${mcp_dir}" "${inner}"
' EXIT INT TERM
printf '\033]2;%s\033\\\\' "$pane_title" >&2 || true
echo "[spawn] pane=$pane_title  mcp_cfg=$mcp_cfg"
echo "[spawn] prompt=$prompt_file"
echo "----"
LOG_DIR="/var/log/atc/agents"
mkdir -p "\$LOG_DIR" 2>/dev/null || LOG_DIR="/tmp/atc-agents"
mkdir -p "\$LOG_DIR" 2>/dev/null || true
LOG_FILE="\$LOG_DIR/\$(printf '%s' "$pane_title" | tr -sc 'a-zA-Z0-9_-' '_').log"
printf '[%s] [spawn] identity=%s\n' "\$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$pane_title" >> "\$LOG_FILE" 2>/dev/null || true
export ATC_CHILD_TOKEN="${ATC_CHILD_TOKEN:-}"
export ATC_MCP_URL="${ATC_MCP_URL}"
export AIRL_AGENT_ROLE="${_agent_role}"
export AIRL_AGENT_IDENTITY="${_agent_identity}"
export AIRL_AGENT_PROJECT="${_agent_project}"
export AIRL_AGENT_ISSUE_REF="${_agent_issue_ref}"
export AIRL_AGENT_CHUNK_ID="${_agent_chunk_id}"
claude \\
    --model "${ATC_SPAWN_MODEL:-claude-sonnet-4-6}" \\
    --mcp-config "$mcp_cfg" \\
    --allowedTools "$ATC_CLAUDE_ALLOWED_TOOLS" \\
    --output-format stream-json --verbose --include-partial-messages \\
    -p "\$(cat "$prompt_file")" \\
  | tee >("$ATC_STREAM_PRETTY" >> "\$LOG_FILE" 2>/dev/null || true) | "$ATC_STREAM_PRETTY" || true
ec=\${PIPESTATUS[0]}
# Report token usage to ATC if a usage file was written
USAGE_FILE="/tmp/atc-usage-\$(printf '%s' "$pane_title" | tr -s ':' '_').json"
if [ -f "\$USAGE_FILE" ] && command -v claude >/dev/null 2>&1; then
    TOK_IN="\$(python3 -c "import json,sys; d=json.load(open('\$USAGE_FILE')); print(d.get('tokens_in',0))" 2>/dev/null || echo 0)"
    TOK_OUT="\$(python3 -c "import json,sys; d=json.load(open('\$USAGE_FILE')); print(d.get('tokens_out',0))" 2>/dev/null || echo 0)"
    echo "[spawn] usage: in=\$TOK_IN out=\$TOK_OUT"
    rm -f "\$USAGE_FILE"
fi
echo "----"
echo "[spawn] claude exited (ec=\$ec). Pane will close in 30s; press any key to keep open."
read -t 30 -n 1 _ || true
EOF
        chmod +x "$inner"

        # Detach the outer trap so it doesn't rm the MCP cfg before
        # tmux's child has read it.
        trap - EXIT INT TERM
        tmux set-option -g pane-border-status top 2>/dev/null || true
        local session_id
        session_id="$(tmux display-message -p '#{session_id}' 2>/dev/null || echo noSession)"

        local new_pane_id

        case "$pane_title" in
            wk:*)
                # Workers get a dedicated tmux window per project, named by project.
                # Window 0 stays: Director (left) + Supervisors (right).
                local worker_project
                worker_project="$(printf '%s' "$pane_title" | cut -d: -f2)"
                local wk_pane_file="/tmp/atc-wk-pane-${session_id}-${worker_project}"
                local wk_pane=""
                if [ -f "$wk_pane_file" ]; then
                    wk_pane="$(cat "$wk_pane_file")"
                    if ! tmux list-panes -a -F '#{pane_id}' 2>/dev/null | grep -qF "$wk_pane"; then
                        wk_pane=""
                    fi
                fi
                if [ -n "$wk_pane" ]; then
                    # Additional worker: split within the existing project window
                    new_pane_id="$(tmux split-window -d -v -p 50 -t "$wk_pane" -P -F '#{pane_id}' "$inner")"
                else
                    # First worker for this project: open a new named window
                    new_pane_id="$(tmux new-window -d -n "$worker_project" -P -F '#{pane_id}' "$inner")"
                fi
                printf '%s' "$new_pane_id" > "$wk_pane_file"
                # Rebalance the worker window with main-vertical layout.
                local wk_window
                wk_window="$(tmux display-message -p -t "$new_pane_id" '#{window_id}' 2>/dev/null || echo "")"
                if [ -n "$wk_window" ]; then
                    tmux set-window-option -t "$wk_window" main-pane-width "50%" 2>/dev/null || true
                    tmux select-layout -t "$wk_window" main-vertical 2>/dev/null || true
                fi
                ;;
            *)
                # Supervisors: 2-column layout in window 0 — director left, supervisors stacked right.
                local sup_pane_file="/tmp/atc-sup-pane-${session_id}"
                local sup_pane=""
                if [ -f "$sup_pane_file" ]; then
                    sup_pane="$(cat "$sup_pane_file")"
                    if ! tmux list-panes -a -F '#{pane_id}' 2>/dev/null | grep -qF "$sup_pane"; then
                        sup_pane=""
                    fi
                fi
                if [ -n "$sup_pane" ]; then
                    new_pane_id="$(tmux split-window -d -v -p 50 -t "$sup_pane" -P -F '#{pane_id}' "$inner")"
                else
                    new_pane_id="$(tmux split-window -d -h -p 50 ${ATC_DIRECTOR_PANE:+-t "$ATC_DIRECTOR_PANE"} -P -F '#{pane_id}' "$inner")"
                fi
                printf '%s' "$new_pane_id" > "$sup_pane_file"
                # Rebalance the supervisor window with main-vertical layout.
                local sup_window
                sup_window="$(tmux display-message -p -t "$new_pane_id" '#{window_id}' 2>/dev/null || echo "")"
                if [ -n "$sup_window" ]; then
                    tmux set-window-option -t "$sup_window" main-pane-width "50%" 2>/dev/null || true
                    tmux select-layout -t "$sup_window" main-vertical 2>/dev/null || true
                fi
                ;;
        esac

        # Write the agent identity to a temp file keyed by pane ID so the
        # global pane-exited hook can look it up for unregistration.
        if [ -n "${_agent_identity:-}" ] && [ -n "$new_pane_id" ]; then
            printf '%s' "$_agent_identity" > \
                "/tmp/atc-pane-identity-${session_id}-${new_pane_id}" 2>/dev/null || true
        fi

        exec true
    fi

    local prompt_content
    prompt_content="$(cat "$prompt_file")"
    # Disable the caller's EXIT trap before exec — bash fires EXIT traps on
    # exec, which would delete the MCP config before claude reads it.
    # The /tmp dir is left behind; that's acceptable for a session-scoped file.
    trap - EXIT INT TERM
    exec claude \
        --model "${ATC_SPAWN_MODEL:-claude-sonnet-4-6}" \
        --mcp-config "$mcp_cfg" \
        --allowedTools "$ATC_CLAUDE_ALLOWED_TOOLS" \
        -p "$prompt_content"
}
