#!/usr/bin/env bash
# Start the AIRL Slack bot in the foreground.
# Designed for launchd/systemd/tmux — exec's the bot so the supervisor owns PID 1.
# Writes a PID file under logs/ so status/stop scripts can find it.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
LOG_DIR="${AIRL_SLACKBOT_LOG_DIR:-$ROOT_DIR/logs}"
PID_FILE="$LOG_DIR/slackbot.pid"

mkdir -p "$LOG_DIR"

for var in SLACK_BOT_TOKEN SLACK_APP_TOKEN; do
    if [[ -z "${!var:-}" ]]; then
        echo "ERROR: $var is not set." >&2
        echo "See docs/slack-setup.md for setup instructions." >&2
        exit 1
    fi
done

if ! python3 -c "import slack_bolt" 2>/dev/null; then
    echo "Installing slack-bolt..." >&2
    pip3 install --quiet "slack-bolt>=1.18"
fi

export AIRL_WORKFLOW_DIR="${AIRL_WORKFLOW_DIR:-$ROOT_DIR}"
export SLACK_NOTIFY_PORT="${SLACK_NOTIFY_PORT:-7655}"

echo "$$" > "$PID_FILE"
# Remove PID file on exit — but only if it still points at us (avoid racing a restart).
cleanup() {
    if [[ -f "$PID_FILE" ]] && [[ "$(cat "$PID_FILE" 2>/dev/null)" == "$$" ]]; then
        rm -f "$PID_FILE"
    fi
}
trap cleanup EXIT

echo "Starting AIRL Slack bot (pid=$$)"
echo "  Notify listener: http://127.0.0.1:${SLACK_NOTIFY_PORT}/notify"
echo "  Healthz:         http://127.0.0.1:${SLACK_NOTIFY_PORT}/healthz"
echo "  Workflow dir:    $AIRL_WORKFLOW_DIR"
echo "  Log dir:         $LOG_DIR"

exec python3 "$ROOT_DIR/web/slack_bot.py"
