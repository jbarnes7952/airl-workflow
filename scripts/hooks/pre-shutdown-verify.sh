#!/usr/bin/env bash
# PreToolUse hook: block shutdown_request SendMessages when the target agent
# has active children or active worktrees recorded in ATC Postgres.
#
# v2 rewrite — queries ATC Postgres (source of truth) instead of the retired
# v1 SQLite DB. Fails open (exit 0) if Postgres is unreachable or the target
# can't be resolved: the Director is expected to self-verify in that case,
# and false-positive blocks (v1 DB stale state) are worse than missed checks.
#
# Connection config: loaded from config/config.yaml via scripts/lib/load-config.sh,
# then layered with ~/.atc-client.env, then standard libpq env vars
# (PGHOST/PGPORT/PGUSER/PGPASSWORD/PGDATABASE). Hardcoded values are last resort.
#
# Exit 0 = allow. Exit 2 = block with message shown to Claude.
set -euo pipefail

INPUT="$(cat)"

# --- 1. Only act on shutdown_request messages ---
MESSAGE="$(printf '%s' "$INPUT" | python3 -c "
import sys, json
d = json.load(sys.stdin)
msg = d.get('tool_input', {}).get('message', '')
if isinstance(msg, dict) and msg.get('type') == 'shutdown_request':
    print('shutdown')
elif isinstance(msg, str) and 'shutdown_request' in msg:
    print('shutdown')
else:
    print('')
" 2>/dev/null || echo "")"

[[ "$MESSAGE" == "shutdown" ]] || exit 0

TARGET="$(printf '%s' "$INPUT" | python3 -c "
import sys, json
print(json.load(sys.stdin).get('tool_input', {}).get('to', ''))
" 2>/dev/null || echo "")"

[[ -n "$TARGET" ]] || exit 0

# --- 2. Load ATC Postgres connection config ---
_hook_dir="$(cd "$(dirname "$0")" && pwd)"
# shellcheck disable=SC1091
source "$_hook_dir/../lib/load-config.sh"
if [[ -f "${ATC_CLIENT_ENV:-$HOME/.atc-client.env}" ]]; then
    set -a; source "${ATC_CLIENT_ENV:-$HOME/.atc-client.env}"; set +a
fi
: "${PGHOST:=192.168.0.135}"
: "${PGPORT:=5433}"
: "${PGUSER:=atc}"
: "${PGDATABASE:=atc}"
export PGHOST PGPORT PGUSER PGDATABASE PGPASSWORD PGCONNECT_TIMEOUT="${PGCONNECT_TIMEOUT:-3}"

command -v psql >/dev/null 2>&1 || exit 0   # psql missing → fail open

# --- 3. Translate teammate name → ATC identity pattern ---
# Teammate names are e.g. "supervisor-airl-workflow"; ATC identities are
# "role:project:user:instance". Accept either form. If the TARGET contains a
# colon, treat it as an exact identity; otherwise derive role + project by
# splitting on the first hyphen ("supervisor-airl-workflow" → role=supervisor,
# project=airl-workflow).
if [[ "$TARGET" == *:* ]]; then
    IDENTITY_EXPR="identity = '$TARGET' OR parent_identity = '$TARGET'"
    PROJECT_EXPR=""
else
    ROLE="${TARGET%%-*}"
    PROJECT="${TARGET#*-}"
    IDENTITY_EXPR="(role = '$ROLE' AND project = '$PROJECT')"
    PROJECT_EXPR="AND repo = '$PROJECT'"
fi

# --- 4. Active children (agents where parent matches the target) ---
# For colon-identity TARGETs: children have parent_identity = TARGET.
# For hyphen-form TARGETs: children have a parent_identity whose role/project
# segment matches; use a LIKE on role:project: prefix.
if [[ "$TARGET" == *:* ]]; then
    CHILD_WHERE="parent_identity = '$TARGET'"
else
    CHILD_WHERE="parent_identity LIKE '${ROLE}:${PROJECT}:%'"
fi

ACTIVE_CHILDREN=$(psql -tAq -c "
    SELECT COUNT(*) FROM agents
    WHERE status = 'active' AND ($CHILD_WHERE);
" 2>/dev/null || echo "?")

[[ "$ACTIVE_CHILDREN" == "?" ]] && exit 0   # connection failed → fail open

CHILD_LIST=""
if [[ "$ACTIVE_CHILDREN" -gt 0 ]]; then
    CHILD_LIST=$(psql -tAq -c "
        SELECT identity || '  (' || role || ', ' || COALESCE(project,'-') || ')'
        FROM agents
        WHERE status = 'active' AND ($CHILD_WHERE)
        ORDER BY identity;
    " 2>/dev/null || echo "(child query failed)")
fi

# --- 5. Active worktrees tied to the agent ---
if [[ "$TARGET" == *:* ]]; then
    WT_WHERE="owner_identity = '$TARGET' OR worker_id = '$TARGET'"
else
    WT_WHERE="(owner_identity LIKE '${ROLE}:${PROJECT}:%' OR repo = '$PROJECT')"
fi

ACTIVE_WT=$(psql -tAq -c "
    SELECT COUNT(*) FROM worktrees
    WHERE status IN ('active','submitted') AND ($WT_WHERE);
" 2>/dev/null || echo "0")

WT_LIST=""
if [[ "$ACTIVE_WT" -gt 0 ]]; then
    WT_LIST=$(psql -tAq -c "
        SELECT name || '  (' || status || ', ' || COALESCE(issue_ref,'-') || ')'
        FROM worktrees
        WHERE status IN ('active','submitted') AND ($WT_WHERE)
        ORDER BY name;
    " 2>/dev/null || echo "(worktree query failed)")
fi

# --- 6. Emit block or allow ---
if [[ "$ACTIVE_CHILDREN" -gt 0 || "$ACTIVE_WT" -gt 0 ]]; then
    {
        echo "SHUTDOWN BLOCKED — agent '$TARGET' still has in-progress work in ATC."
        echo
        if [[ "$ACTIVE_CHILDREN" -gt 0 ]]; then
            echo "Active children ($ACTIVE_CHILDREN):"
            echo "$CHILD_LIST" | sed 's/^/  /'
            echo
        fi
        if [[ "$ACTIVE_WT" -gt 0 ]]; then
            echo "Active worktrees ($ACTIVE_WT):"
            echo "$WT_LIST" | sed 's/^/  /'
            echo
        fi
        echo "Before shutting down, unregister/close the children or finish the worktrees."
    } >&2
    exit 2
fi

exit 0
