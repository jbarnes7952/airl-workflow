#!/usr/bin/env bash
# Uninstall the Slack bot + watchdog launchd agents.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
LA_DIR="$HOME/Library/LaunchAgents"
WRAPPER="$ROOT_DIR/logs/slackbot-launchd-wrapper.sh"

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "This uninstaller targets macOS/launchd." >&2
    exit 1
fi

UID_NUM="$(id -u)"
DOMAIN="gui/$UID_NUM"

for label in com.airl.slackbot com.airl.slackbot-watchdog; do
    plist="$LA_DIR/$label.plist"
    launchctl bootout "$DOMAIN/$label" >/dev/null 2>&1 || true
    if [[ -f "$plist" ]]; then
        rm -f "$plist"
        echo "Removed $plist"
    fi
done

if [[ -f "$WRAPPER" ]]; then
    rm -f "$WRAPPER"
    echo "Removed $WRAPPER"
fi

echo "Uninstalled. Logs in $ROOT_DIR/logs/ preserved."
