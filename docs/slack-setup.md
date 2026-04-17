# Slack Integration Setup

One-time setup to connect the AIRL workflow to Slack.

## 1. Create a Slack App

1. Go to https://api.slack.com/apps → **Create New App** → **From scratch**
2. Name it `AIRL Workflow Bot`, pick your workspace

## 2. Enable Socket Mode

In the app settings sidebar → **Socket Mode** → toggle **Enable Socket Mode** on.

Generate an **App-Level Token** with scope `connections:write`:
- Name it `airl-socket`
- Copy the `xapp-...` token → this is `SLACK_APP_TOKEN`

## 3. Add Bot Scopes

**OAuth & Permissions** → **Bot Token Scopes** → Add:
- `chat:write`
- `chat:write.public`
- `commands`

## 4. Add Slash Command

**Slash Commands** → **Create New Command**:
- Command: `/airl`
- Request URL: _(any URL — not used in Socket Mode, but required by the form)_ `https://example.com/slack`
- Short Description: `AIRL workflow status and requests`
- Usage Hint: `status | queue | running | escalations | versions | request "<desc>"`

## 5. Enable Interactivity

**Interactivity & Shortcuts** → toggle **Interactivity** on.
- Request URL: _(same placeholder)_ `https://example.com/slack`

## 6. Install to Workspace

**Install App** → **Install to Workspace** → Authorize.

Copy the **Bot User OAuth Token** (`xoxb-...`) → this is `SLACK_BOT_TOKEN`.

## 7. Create Channels

Create two channels (or use existing ones):
- `#airl-workflow` — passive notifications (dispatch, merge, release, CI failures, submits)
- `#airl-escalations` — interactive escalation approvals with buttons

Invite the bot to both channels: `/invite @AIRL Workflow Bot`

## 8. Configure Environment

Add to your shell profile (`.bashrc` / `.zshrc`) or the Director's env:

```bash
export SLACK_BOT_TOKEN="xoxb-..."
export SLACK_APP_TOKEN="xapp-..."
export SLACK_NOTIFY_ENABLED=1

# Optional overrides (defaults shown):
export AIRL_SLACK_CHANNEL="#airl-workflow"
export AIRL_SLACK_ESCALATION_CHANNEL="#airl-escalations"
export SLACK_NOTIFY_PORT=7655
```

## 9. Start the Bot

For a one-off foreground run (development):

```bash
bash scripts/slackbot-start.sh
```

For persistent operation with auto-restart + health monitoring, skip to
"Keeping the Bot Running" below.

The bot will:
- Connect to Slack via WebSocket (Socket Mode — no public URL needed)
- Start an internal HTTP listener on `http://127.0.0.1:7655/notify` (+ `/healthz`)
- Begin receiving notifications from workflow scripts

## 10. Verify

**Notifications:**
```bash
# Trigger a test notification (requires SLACK_NOTIFY_ENABLED=1 and bot running)
source scripts/lib/slack-notify.sh
slack_notify "dispatch" '{"issue_ref":"test-001","project":"AIRL","worker_id":"worker:airl:test:01","priority":10,"title":"Test notification"}'
```
Expect a message in `#airl-workflow`.

**Escalation buttons:**
```bash
# Create a test escalation (requires an active submission in the DB)
bash scripts/escalate.sh <submission-id> "Test escalation" "Code" "Testing Slack integration"
```
Expect an interactive message with Re-scope / Re-assign / Cancel buttons in `#airl-escalations`.

**Slash commands:**
In Slack, type `/airl status` — expect an ephemeral reply with workflow stats.

## Keeping the Bot Running

### macOS (launchd — recommended)

The repo ships with launchd templates for the bot and a watchdog that pings
`/healthz` every 60 seconds. Auto-restart on crash, alert on hang.

```bash
# 1. Put your tokens in a file readable only by you.
mkdir -p ~/.config/airl && chmod 700 ~/.config/airl
cat > ~/.config/airl/slack.env <<'EOF'
export SLACK_BOT_TOKEN=xoxb-...
export SLACK_APP_TOKEN=xapp-...
export AIRL_SLACK_CHANNEL=#airl-workflow
export AIRL_SLACK_ESCALATION_CHANNEL=#airl-escalations
EOF
chmod 600 ~/.config/airl/slack.env

# 2. Install the launchd agents (bot + watchdog).
SLACK_ENV_FILE=~/.config/airl/slack.env bash scripts/slackbot-install-launchd.sh

# 3. Verify.
bash scripts/slackbot-status.sh

# Remove later:
bash scripts/slackbot-uninstall-launchd.sh
```

What the installer does:
- Generates `logs/slackbot-launchd-wrapper.sh` that `source`s your env file
  and `exec`s `scripts/slackbot-start.sh`. Secrets never land in the plist.
- Renders the templates from `deploy/launchd/` into
  `~/Library/LaunchAgents/com.airl.slackbot.plist` and
  `com.airl.slackbot-watchdog.plist`, substituting `@ROOT_DIR@` / `@HOME@`.
- Bootstraps both into the user `gui` domain.

### Linux (systemd)

```ini
# /etc/systemd/system/airl-slack-bot.service
[Unit]
Description=AIRL Slack Bot
After=network-online.target
Wants=network-online.target

[Service]
Type=exec
EnvironmentFile=/home/USER/.config/airl/slack.env
ExecStart=/home/USER/repos/airl-workflow/scripts/slackbot-start.sh
Restart=on-failure
RestartSec=10

[Install]
WantedBy=default.target
```

```ini
# /etc/systemd/system/airl-slack-bot-watchdog.service
[Unit]
Description=AIRL Slack Bot Watchdog
[Service]
Type=oneshot
ExecStart=/home/USER/repos/airl-workflow/scripts/slackbot-watchdog.sh
```

```ini
# /etc/systemd/system/airl-slack-bot-watchdog.timer
[Unit]
Description=Run AIRL Slack Bot Watchdog every 60s
[Timer]
OnBootSec=30
OnUnitActiveSec=60
[Install]
WantedBy=timers.target
```

## Monitoring

### `/healthz`

The bot exposes `GET /healthz` on the same port as `/notify` (default 7655).
Returns 200 JSON when the Socket Mode client is connected, the heartbeat
thread is fresh (last beat < 45s ago), and the SQLite DB is readable. Returns
503 otherwise, with a breakdown:

```json
{
  "status": "unhealthy",
  "socket_connected": false,
  "heartbeat_age_sec": 312.4,
  "heartbeat_stale_after_sec": 45,
  "db_ok": true,
  "db_error": null
}
```

### Watchdog

`scripts/slackbot-watchdog.sh` is a one-shot probe. It writes to `logs/`:

| File | Purpose |
|------|---------|
| `slackbot-watchdog.log`   | One JSON line per run — permanent audit trail |
| `slackbot-watchdog.state` | `{consecutive_failures, last_ok_ts, alert_fired}` |
| `slackbot-watchdog.alert` | Marker file — present iff the bot is currently failing |

Tunables (env):
- `SLACKBOT_WATCHDOG_THRESHOLD` (default `3`) — consecutive fails before alert
- `SLACKBOT_HEALTHZ_TIMEOUT` (default `5`) — curl timeout in seconds
- `SLACK_NOTIFY_PORT` (default `7655`) — healthz port

Hangs and deaths both surface as non-200 probes:
- **Death:** curl fails with connection refused → `http=000`, `process_alive=false`
- **Hang:** curl times out → `http=000`, `process_alive=true`, `elapsed` at the timeout

On alert the watchdog writes to stderr (captured by launchd into
`logs/slackbot-watchdog.stderr.log`) and drops `logs/slackbot-watchdog.alert`.
It deliberately does not call `slack_notify` — that channel goes through the
very bot we're watching.

### Status snapshot

```bash
bash scripts/slackbot-status.sh
```

Prints the launchd state for bot + watchdog, current `/healthz` response,
watchdog state/alert, and the last 5 watchdog runs.

## Disabling Notifications

Simply unset `SLACK_NOTIFY_ENABLED` — the workflow scripts check for this variable before making any network calls. The bot can remain running; it just won't receive events.
