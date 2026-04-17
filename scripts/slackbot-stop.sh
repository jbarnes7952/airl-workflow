#!/usr/bin/env bash
# Stop the Slack bot. Prefers launchctl when the agent is loaded; falls back to
# the PID file for manual runs.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
LOG_DIR="${AIRL_SLACKBOT_LOG_DIR:-$ROOT_DIR/logs}"
PID_FILE="$LOG_DIR/slackbot.pid"
LABEL="com.airl.slackbot"

if [[ "$(uname -s)" == "Darwin" ]] && launchctl list "$LABEL" >/dev/null 2>&1; then
    echo "Unloading launchd agent $LABEL…"
    launchctl bootout "gui/$(id -u)" "$HOME/Library/LaunchAgents/$LABEL.plist" 2>/dev/null \
        || launchctl unload "$HOME/Library/LaunchAgents/$LABEL.plist"
    exit 0
fi

if [[ ! -f "$PID_FILE" ]]; then
    echo "No PID file at $PID_FILE — bot not running under this script?" >&2
    exit 1
fi

PID="$(cat "$PID_FILE")"
if ! kill -0 "$PID" 2>/dev/null; then
    echo "Stale PID $PID — cleaning up."
    rm -f "$PID_FILE"
    exit 0
fi

echo "Stopping slack bot pid=$PID"
kill "$PID"
for _ in $(seq 1 20); do
    kill -0 "$PID" 2>/dev/null || { rm -f "$PID_FILE"; exit 0; }
    sleep 0.25
done
echo "Bot did not stop within 5s — sending SIGKILL." >&2
kill -9 "$PID" 2>/dev/null || true
rm -f "$PID_FILE"
