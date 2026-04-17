#!/usr/bin/env bash
# One-shot status view for the Slack bot: launchd state, /healthz, recent watchdog runs.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
LOG_DIR="${AIRL_SLACKBOT_LOG_DIR:-$ROOT_DIR/logs}"
PORT="${SLACK_NOTIFY_PORT:-7655}"
LABEL="com.airl.slackbot"
WATCHDOG_LABEL="com.airl.slackbot-watchdog"

echo "=== Slack bot ==="
if [[ "$(uname -s)" == "Darwin" ]]; then
    for lbl in "$LABEL" "$WATCHDOG_LABEL"; do
        if launchctl list "$lbl" >/dev/null 2>&1; then
            launchctl list "$lbl" | awk -v L="$lbl" '
                /"PID"/        {print L " PID = " $3}
                /"LastExitStatus"/ {print L " LastExit = " $3}
            '
        else
            echo "$lbl: not loaded"
        fi
    done
fi

echo
echo "=== /healthz ==="
if curl -s -o /tmp/slackbot-healthz.$$ -w 'http=%{http_code} time=%{time_total}s\n' \
        --connect-timeout 2 --max-time 5 \
        "http://127.0.0.1:${PORT}/healthz" 2>/dev/null; then
    python3 -m json.tool < /tmp/slackbot-healthz.$$ 2>/dev/null || cat /tmp/slackbot-healthz.$$
    rm -f /tmp/slackbot-healthz.$$
else
    echo "  probe failed (no listener on port $PORT)"
fi

echo
echo "=== watchdog state ==="
if [[ -f "$LOG_DIR/slackbot-watchdog.state" ]]; then
    python3 -m json.tool < "$LOG_DIR/slackbot-watchdog.state" 2>/dev/null \
        || cat "$LOG_DIR/slackbot-watchdog.state"
else
    echo "  no state file (watchdog hasn't run yet)"
fi

if [[ -f "$LOG_DIR/slackbot-watchdog.alert" ]]; then
    echo
    echo "=== ACTIVE ALERT ==="
    cat "$LOG_DIR/slackbot-watchdog.alert"
fi

echo
echo "=== last 5 watchdog runs ==="
if [[ -f "$LOG_DIR/slackbot-watchdog.log" ]]; then
    tail -5 "$LOG_DIR/slackbot-watchdog.log"
else
    echo "  no watchdog log yet"
fi
