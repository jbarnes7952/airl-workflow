#!/usr/bin/env bash
# Start the AIRL Workflow Slack bot.
# Validates env vars, installs deps if needed, then runs the bot.
#
# Usage:
#   export SLACK_BOT_TOKEN="xoxb-..."
#   export SLACK_APP_TOKEN="xapp-..."
#   export SLACK_NOTIFY_ENABLED=1
#   bash web/slack_bot_start.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"

# ── Validate required env vars ────────────────────────────────────────────────
for var in SLACK_BOT_TOKEN SLACK_APP_TOKEN; do
    if [[ -z "${!var:-}" ]]; then
        echo "ERROR: $var is not set."
        echo "See docs/slack-setup.md for setup instructions."
        exit 1
    fi
done

# ── Install Python deps if not present ───────────────────────────────────────
if ! python3 -c "import slack_bolt" 2>/dev/null; then
    echo "Installing slack-bolt..."
    pip3 install --quiet "slack-bolt>=1.18"
fi

# ── Optional: set workflow dir ────────────────────────────────────────────────
export AIRL_WORKFLOW_DIR="${AIRL_WORKFLOW_DIR:-$ROOT_DIR}"

echo "Starting AIRL Slack bot..."
echo "  Notify listener: http://127.0.0.1:${SLACK_NOTIFY_PORT:-7655}/notify"
echo "  Workflow dir:    $AIRL_WORKFLOW_DIR"
echo "  Channel:         ${AIRL_SLACK_CHANNEL:-#airl-workflow}"
echo "  Escalations:     ${AIRL_SLACK_ESCALATION_CHANNEL:-#airl-escalations}"
echo ""

exec python3 "$SCRIPT_DIR/slack_bot.py"
