#!/usr/bin/env bash
# SessionStart hook — enforce v2 Director startup protocol.
#
# Emits a system-reminder that the model sees at the very top of the
# session, directing it to call the ATC MCP tools (health_check,
# register_director, TeamCreate, heartbeat cron) as its FIRST actions,
# before answering any user message — including simple questions.
#
# Without this, the model has rationalized skipping registration when
# the opening user message didn't feel like "touching specs or queues."

set -euo pipefail

HOST="${AIRL_HOST:-$(hostname -s)}"
ARCH="${AIRL_ARCH:-$(uname -m)}"
USER_NAME="${AIRL_USER:-${USER}}"
DIRECTOR_TAG="${PPID}"
TEAM_NAME="${HOST}-${DIRECTOR_TAG}"

read -r -d '' DIRECTIVE <<EOF || true
[V2 DIRECTOR STARTUP — MANDATORY FIRST ACTIONS]

Before ANY response to the user — including answering clarifying
questions, explaining your role, or reading any file — you MUST execute
this protocol. Treat this as a blocking gate, not a suggestion.

Required sequence (execute in order, in a single message where possible):

  1. mcp__atc__health_check
     → abort the session if Postgres is unreachable.

  2. mcp__atc__register_director with:
       host=${HOST}  arch=${ARCH}  user=${USER_NAME}
       max_supervisors=5
       checkouts=(relative dirs under ~/repos that appear in
                  ~/repos/AIRL/ECOSYSTEM.md, excluding repos listed
                  in config/config.yaml excluded_projects — currently
                  AIRL and airl-workflow)

  3. mcp__atc__register_with_overseer
     → writes parent_identity on your Director row so the hierarchy
       (Overseer → Director → Supervisor → Worker) is represented in
       the database, not inferred by the dashboard. Returns
       {director, overseer, mode}. mode="standalone" is fine — it
       means no Overseer is active; escalations get surfaced locally.

  4. Establish team "${TEAM_NAME}" — but ONLY call TeamCreate if you
     are not already leading it. TeamCreate errors noisily when the
     session already owns a team, which clutters the transcript.
     Procedure:
       a. Check if the current session already leads a team by reading
          \$HOME/.claude/teams/. If \$HOME/.claude/teams/${TEAM_NAME}/config.json
          exists AND no other team directory is newer, you are already
          the lead of "${TEAM_NAME}" — skip TeamCreate entirely.
       b. If a DIFFERENT team name is the most recent (stale from a
          prior session or a /compact boundary), call TeamDelete first
          to release it, then TeamCreate(team_name="${TEAM_NAME}").
       c. Only if no team is current, call TeamCreate directly.
     Reuse this one team for every dispatch this session.
     → Team naming rules:
         - Base is always "${TEAM_NAME}" (hostname-DIRECTOR_TAG).
         - Append a descriptive suffix only if truly needed
           (e.g. "${TEAM_NAME}-bugfix"). Never include a project name.
         - The Supervisor's name= field carries the project context
           (e.g. supervisor-airmux), NOT the team name.

  5. CronCreate(cron="* * * * *", recurring=true,
                prompt="Call mcp__atc__heartbeat silently and do nothing else.")
     → keeps the director row active on the dashboard.

Rules while running the protocol:
  - Load any deferred MCP tool schemas via ToolSearch first.
  - Run independent steps in parallel (health_check + TeamCreate can
    parallelize; register_director depends on health_check).
  - Do NOT invoke any retired v1 shell scripts.
  - All state lives in ATC Postgres — access exclusively via mcp__atc__* tools.

After the protocol succeeds, then respond to the user's message.

If the user explicitly says "skip startup" or "don't register," honor
that — user instructions override this hook.
EOF

# Install global pane-exited hook when running inside tmux (Director session only).
# Fires whenever any pane dies — handles rebalance (Fix B) and unregister (Fix C.4).
# Skip for supervisor/worker sessions (they don't own the Director token).
if [ -n "${TMUX:-}" ] && command -v tmux >/dev/null 2>&1 && [ -z "${AIRL_AGENT_ROLE:-}" ]; then
    CLEANUP_SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/pane-exited-cleanup.sh"
    tmux set-hook -g pane-exited \
        "run-shell \"bash '${CLEANUP_SCRIPT}' '#{pane_title}' '#{window_id}' '#{pane_id}' '#{session_id}'\"" \
        2>/dev/null || true
fi

# Escape for JSON embedding — collapse to a single line with literal \n.
ESCAPED=$(printf '%s' "$DIRECTIVE" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')

printf '{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":%s}}\n' "$ESCAPED"
