#!/usr/bin/env bash
# pre-gh-runaway-guard.sh — PreToolUse hook that kills runaway gh-poll processes.
# Runs before every Bash tool call. If gh/gh-poll processes exceed the threshold,
# kills them all and blocks the tool call until cleanup is confirmed.
set -euo pipefail

MAX_GH_PROCS="${MAX_GH_PROCS:-30}"
MAX_GH_POLL_PROCS="${MAX_GH_POLL_PROCS:-3}"

gh_count=$(pgrep -cu "$(id -u)" -f 'gh (issue|repo|api)' 2>/dev/null || echo 0)
poll_count=$(pgrep -cu "$(id -u)" -f 'gh-poll' 2>/dev/null || echo 0)

if [[ "$gh_count" -lt "$MAX_GH_PROCS" && "$poll_count" -lt "$MAX_GH_POLL_PROCS" ]]; then
    exit 0
fi

# Runaway detected — kill everything and warn
pkill -9 -u "$(id -u)" -f 'gh-poll' 2>/dev/null || true
pkill -9 -u "$(id -u)" -f 'gh (issue|repo|api)' 2>/dev/null || true
sleep 1

surviving=$(pgrep -cu "$(id -u)" -f 'gh (issue|repo|api)' 2>/dev/null || echo 0)

cat <<EOF
{"hookSpecificOutput":{"hookEventName":"PreToolUse","decision":"block","reason":"[gh-runaway-guard] KILLED runaway processes: ${gh_count} gh + ${poll_count} gh-poll (limits: ${MAX_GH_PROCS}/${MAX_GH_POLL_PROCS}). ${surviving} gh processes surviving. Do NOT relaunch gh-poll-loop.sh — investigate why it spawned duplicates."}}
EOF
