#!/usr/bin/env bash
# Slack bot liveness watchdog.
# One-shot: pings /healthz, records the result, and alerts after N consecutive
# failures. Designed to run from launchd (StartInterval=60) or cron.
#
# Exit codes:
#   0 — always (so the supervisor doesn't throttle the watchdog itself)
#
# Side effects:
#   - appends one JSON line to $LOG_DIR/slackbot-watchdog.log per run
#   - maintains $LOG_DIR/slackbot-watchdog.state (JSON: consecutive_failures, last_ok_ts, alert_fired)
#   - on the Nth consecutive failure, writes $LOG_DIR/slackbot-watchdog.alert and
#     (if SLACK_NOTIFY_ENABLED is unset) prints to stderr. We do NOT call the
#     slack-notify bridge — that would be useless when the bot is the thing down.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
LOG_DIR="${AIRL_SLACKBOT_LOG_DIR:-$ROOT_DIR/logs}"
PORT="${SLACK_NOTIFY_PORT:-7655}"
TIMEOUT_SEC="${SLACKBOT_HEALTHZ_TIMEOUT:-5}"
FAIL_THRESHOLD="${SLACKBOT_WATCHDOG_THRESHOLD:-3}"
LABEL="com.airl.slackbot"

mkdir -p "$LOG_DIR"
LOG_FILE="$LOG_DIR/slackbot-watchdog.log"
STATE_FILE="$LOG_DIR/slackbot-watchdog.state"
ALERT_FILE="$LOG_DIR/slackbot-watchdog.alert"
PID_FILE="$LOG_DIR/slackbot.pid"

now_iso() { date -u +"%Y-%m-%dT%H:%M:%SZ"; }

read_state() {
    if [[ -f "$STATE_FILE" ]]; then
        cat "$STATE_FILE"
    else
        echo '{"consecutive_failures":0,"last_ok_ts":null,"alert_fired":false}'
    fi
}

write_state() {
    # args: consecutive_failures, last_ok_ts (quoted or null), alert_fired
    printf '{"consecutive_failures":%s,"last_ok_ts":%s,"alert_fired":%s}\n' \
        "$1" "$2" "$3" > "$STATE_FILE"
}

# Is the bot process even there? Two signals:
#   - launchd says it has a PID for the label
#   - or the manual PID file points at a live process
process_alive() {
    if [[ "$(uname -s)" == "Darwin" ]] && launchctl list "$LABEL" 2>/dev/null | awk '$1 ~ /^[0-9]+$/' | grep -q .; then
        return 0
    fi
    if [[ -f "$PID_FILE" ]]; then
        local pid; pid="$(cat "$PID_FILE" 2>/dev/null || echo "")"
        [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null && return 0
    fi
    return 1
}

# Probe /healthz. Capture body + http code + elapsed time.
probe() {
    local tmp; tmp="$(mktemp)"
    local http_code elapsed
    # curl -w emits two numbers we parse: http_code and total_time
    local w
    if ! w=$(curl -s -o "$tmp" \
        --connect-timeout 2 --max-time "$TIMEOUT_SEC" \
        -w '%{http_code} %{time_total}' \
        "http://127.0.0.1:${PORT}/healthz" 2>/dev/null); then
        # curl itself failed (no listener, timeout, etc.)
        rm -f "$tmp"
        echo "000 timeout ''"
        return
    fi
    http_code="${w% *}"; elapsed="${w#* }"
    local body; body="$(tr -d '\n' < "$tmp" | head -c 400)"
    rm -f "$tmp"
    printf '%s %s %q\n' "$http_code" "$elapsed" "$body"
}

state="$(read_state)"
prev_fail="$(echo "$state" | python3 -c 'import sys,json; print(json.load(sys.stdin).get("consecutive_failures",0))')"
alert_fired="$(echo "$state" | python3 -c 'import sys,json; print(str(json.load(sys.stdin).get("alert_fired",False)).lower())')"

ts="$(now_iso)"
proc_ok="false"; process_alive && proc_ok="true"

probe_result="$(probe)"
http_code="$(echo "$probe_result" | awk '{print $1}')"
elapsed="$(echo "$probe_result" | awk '{print $2}')"
body="$(echo "$probe_result" | awk '{for(i=3;i<=NF;i++) printf "%s ", $i}' | sed "s/^'//; s/' *$//")"

healthy="false"
if [[ "$http_code" == "200" ]]; then
    healthy="true"
fi

if [[ "$healthy" == "true" ]]; then
    new_fail=0
    new_alert="false"
    if [[ "$alert_fired" == "true" ]]; then
        # Recovery — clear the alert flag and file
        rm -f "$ALERT_FILE"
        echo "{\"ts\":\"$ts\",\"event\":\"recovered\"}" >> "$LOG_FILE"
    fi
    write_state "$new_fail" "\"$ts\"" "$new_alert"
else
    new_fail=$((prev_fail + 1))
    # preserve last_ok_ts from prior state
    last_ok="$(echo "$state" | python3 -c 'import sys,json; v=json.load(sys.stdin).get("last_ok_ts"); print("null" if v is None else "\""+v+"\"")')"
    new_alert="$alert_fired"
    if (( new_fail >= FAIL_THRESHOLD )) && [[ "$alert_fired" != "true" ]]; then
        new_alert="true"
        # Cheap, local alert: a marker file + stderr line. The supervisor (launchd)
        # captures stderr; the marker file lets ops dashboards detect the condition.
        {
            echo "ALERT: slack bot unhealthy for $new_fail consecutive probes"
            echo "  last probe: http=$http_code elapsed=${elapsed}s process_alive=$proc_ok"
            echo "  body: $body"
            echo "  time: $ts"
        } > "$ALERT_FILE"
        echo "slackbot-watchdog ALERT: bot unhealthy ($new_fail consecutive fails, http=$http_code, process_alive=$proc_ok)" >&2
    fi
    write_state "$new_fail" "$last_ok" "$new_alert"
fi

# Append one JSON line per run
printf '{"ts":"%s","healthy":%s,"http":"%s","elapsed":"%s","process_alive":%s,"consecutive_failures":%s,"alert_fired":%s}\n' \
    "$ts" "$healthy" "$http_code" "$elapsed" "$proc_ok" "$new_fail" "$new_alert" >> "$LOG_FILE"

exit 0
