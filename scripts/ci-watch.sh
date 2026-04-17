#!/usr/bin/env bash
# ci-watch.sh — Poll GitHub Actions for CI failures and dispatch fix issues.
#
# Usage:
#   bash scripts/ci-watch.sh            # check all watched repos, dispatch new failures
#   bash scripts/ci-watch.sh --dry-run  # print what would be dispatched, no DB writes
#
# Called by director-poll.sh on each poll cycle. Exits cleanly (0) on network
# errors or unauthenticated gh — never fails the poll loop.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
ARTIFACTS_DIR="$ROOT_DIR/artifacts/ci-failures"
DRY_RUN=false

[[ "${1:-}" == "--dry-run" ]] && DRY_RUN=true

# ── Feature flag ─────────────────────────────────────────────────────────────
# Set CI_WATCH_ENABLED=1 to enable. Off by default to prevent spurious
# CI-fix issues when GitHub CI is intentionally disabled.
if [[ "${CI_WATCH_ENABLED:-0}" != "1" ]]; then
    echo "[ci-watch] disabled (CI_WATCH_ENABLED != 1) — skipping"
    exit 0
fi

# ── Prerequisites ────────────────────────────────────────────────────────────

# Exit cleanly if gh is not available or not authenticated
if ! command -v gh &>/dev/null; then
    echo "[ci-watch] gh CLI not found — skipping"
    exit 0
fi
if ! gh auth status &>/dev/null 2>&1; then
    echo "[ci-watch] gh not authenticated — skipping (run: gh auth login)"
    exit 0
fi
if [[ ! -f "$DB" ]]; then
    echo "[ci-watch] DB not found at $DB — skipping"
    exit 0
fi

mkdir -p "$ARTIFACTS_DIR"

# ── Load watched repos ───────────────────────────────────────────────────────
source "$SCRIPT_DIR/lib/ci-repos.sh"

if [[ "${#CI_WATCHED_REPOS[@]}" -eq 0 ]]; then
    echo "[ci-watch] No repos configured — skipping"
    exit 0
fi

if [[ -z "${_GH_OWNER:-}" ]]; then
    echo "[ci-watch] WARNING: could not determine GitHub owner — check ci-repos.sh"
    exit 0
fi

# ── Process each watched repo ────────────────────────────────────────────────
NEW_FAILURES=0

for entry in "${CI_WATCHED_REPOS[@]}"; do
    PROJECT="${entry%%:*}"
    GH_REPO="${entry##*:}"

    # Skip if the repo slug is incomplete (owner not resolved)
    if [[ "$GH_REPO" == /* ]] || [[ "$GH_REPO" == :* ]]; then
        echo "[ci-watch] Skipping $PROJECT — repo slug not resolved"
        continue
    fi

    # Only consider failures from the last CI_LOOKBACK_DAYS days (default 3)
    # This prevents flooding the queue with historical failures that are already fixed.
    LOOKBACK_DAYS="${CI_LOOKBACK_DAYS:-3}"
    SINCE_DATE=$(date -d "-${LOOKBACK_DAYS} days" --utc +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
        || date -v "-${LOOKBACK_DAYS}d" -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
        || echo "")  # macOS fallback; empty means no date filter

    # Fetch recent failed/timed-out runs
    RUNS_JSON=$(gh run list \
        --repo "$GH_REPO" \
        --status failure \
        --limit 20 \
        --json databaseId,headSha,name,conclusion,createdAt \
        2>/dev/null) || {
        echo "[ci-watch] WARNING: could not list runs for $GH_REPO"
        continue
    }

    RUNS_JSON_TIMEOUT=$(gh run list \
        --repo "$GH_REPO" \
        --status timed_out \
        --limit 5 \
        --json databaseId,headSha,name,conclusion,createdAt \
        2>/dev/null) || true

    # Merge, filter to lookback window, sort newest-first
    if [[ -n "$SINCE_DATE" ]]; then
        ALL_RUNS=$(echo "$RUNS_JSON $RUNS_JSON_TIMEOUT" \
            | jq -s --arg since "$SINCE_DATE" \
              '[.[] | .[]] | map(select(.createdAt >= $since)) | sort_by(.createdAt) | reverse' \
            2>/dev/null) || continue
    else
        ALL_RUNS=$(echo "$RUNS_JSON $RUNS_JSON_TIMEOUT" \
            | jq -s '[.[] | .[]] | sort_by(.createdAt) | reverse' 2>/dev/null) || continue
    fi

    RUN_COUNT=$(echo "$ALL_RUNS" | jq 'length')
    if [[ "$RUN_COUNT" -eq 0 ]]; then
        echo "[ci-watch] $GH_REPO — no failures found"
        continue
    fi

    echo "[ci-watch] $GH_REPO — checking $RUN_COUNT failed run(s)"

    # Process each run
    while IFS= read -r run; do
        RUN_ID=$(echo "$run" | jq -r '.databaseId')
        HEAD_SHA=$(echo "$run" | jq -r '.headSha')
        WORKFLOW=$(echo "$run" | jq -r '.name')
        CONCLUSION=$(echo "$run" | jq -r '.conclusion')

        # Escape for SQL
        GH_REPO_ESC="${GH_REPO//\'/\'\'}"
        RUN_ID_ESC="${RUN_ID//\'/\'\'}"

        # Skip if already seen in DB
        EXISTING=$(sqlite3 "$DB" \
            "SELECT id FROM ci_failures WHERE repo='$GH_REPO_ESC' AND run_id='$RUN_ID_ESC';" \
            2>/dev/null || echo "")
        if [[ -n "$EXISTING" ]]; then
            continue
        fi

        # Skip if a subsequent passing run for the same workflow already exists.
        # This avoids dispatching fixes for failures that were already resolved
        # by a later commit (e.g. the entire backlog from a known regression).
        FAILURE_CREATED=$(echo "$run" | jq -r '.createdAt')
        WORKFLOW_SLUG=$(echo "$WORKFLOW" | tr ' ' '-' | tr '[:upper:]' '[:lower:]')
        LATEST_PASS=$(gh run list \
            --repo "$GH_REPO" \
            --workflow "$WORKFLOW" \
            --status success \
            --limit 1 \
            --json createdAt \
            --jq '.[0].createdAt // ""' \
            2>/dev/null || echo "")
        if [[ -n "$LATEST_PASS" ]] && [[ "$LATEST_PASS" > "$FAILURE_CREATED" ]]; then
            # A passing run exists after this failure — already resolved, record but don't dispatch
            sqlite3 "$DB" "
INSERT OR IGNORE INTO ci_failures
    (repo, run_id, head_sha, workflow, conclusion, log_path, issue_ref, dispatched_at)
VALUES
    ('$GH_REPO_ESC', '$RUN_ID_ESC', '$HEAD_SHA_ESC',
     '$WORKFLOW_ESC', '$CONCLUSION', '', 'already-fixed', datetime('now'));
" 2>/dev/null || true
            echo "[ci-watch] Skipping $RUN_ID ($WORKFLOW @ ${HEAD_SHA:0:7}) — already fixed by later passing run"
            continue
        fi

        # Build issue ref and title
        RUN_ID_SHORT="${RUN_ID: -6}"
        SHA_SHORT="${HEAD_SHA:0:7}"
        ISSUE_REF="ci-fix-${PROJECT,,}-${RUN_ID_SHORT}"
        TITLE="Fix CI failure: ${WORKFLOW} on ${SHA_SHORT} (${PROJECT})"
        PRIORITY="${CI_PRIORITY[$PROJECT]:-50}"

        if $DRY_RUN; then
            echo "[ci-watch] DRY-RUN: Would dispatch '$ISSUE_REF' — $TITLE"
            continue
        fi

        # Fetch failure log (best-effort, truncated to last 80 lines)
        LOG_PATH="$ARTIFACTS_DIR/${ISSUE_REF}.log"
        echo "=== CI Failure: $GH_REPO run $RUN_ID ===" > "$LOG_PATH"
        echo "Workflow: $WORKFLOW" >> "$LOG_PATH"
        echo "SHA:      $HEAD_SHA" >> "$LOG_PATH"
        echo "Result:   $CONCLUSION" >> "$LOG_PATH"
        echo "" >> "$LOG_PATH"
        gh run view "$RUN_ID" --repo "$GH_REPO" --log-failed 2>/dev/null \
            | tail -80 >> "$LOG_PATH" \
            || echo "(log unavailable)" >> "$LOG_PATH"

        # Record in DB (before dispatch, so duplicate protection holds even if dispatch fails)
        WORKFLOW_ESC="${WORKFLOW//\'/\'\'}"
        HEAD_SHA_ESC="${HEAD_SHA//\'/\'\'}"
        LOG_PATH_REL="artifacts/ci-failures/${ISSUE_REF}.log"
        sqlite3 "$DB" "
INSERT OR IGNORE INTO ci_failures
    (repo, run_id, head_sha, workflow, conclusion, log_path)
VALUES
    ('$GH_REPO_ESC', '$RUN_ID_ESC', '$HEAD_SHA_ESC',
     '$WORKFLOW_ESC', '$CONCLUSION', '$LOG_PATH_REL');
" 2>/dev/null || true

        # Dispatch fix issue
        DISPATCH_OUT=$(bash "$SCRIPT_DIR/dispatch.sh" \
            "$PROJECT" "$ISSUE_REF" "$TITLE" "$PRIORITY" 2>&1) && DISPATCH_OK=true || DISPATCH_OK=false

        if $DISPATCH_OK; then
            # Update ci_failures with the dispatched issue ref and timestamp
            ISSUE_REF_ESC="${ISSUE_REF//\'/\'\'}"
            sqlite3 "$DB" "
UPDATE ci_failures
SET issue_ref='$ISSUE_REF_ESC', dispatched_at=datetime('now')
WHERE repo='$GH_REPO_ESC' AND run_id='$RUN_ID_ESC';
" 2>/dev/null || true
            # Slack notification
            if [[ -n "${SLACK_NOTIFY_ENABLED:-}" ]]; then
                source "$SCRIPT_DIR/lib/slack-notify.sh" 2>/dev/null || true
                slack_notify "ci_failure" \
                    "{\"issue_ref\":\"$ISSUE_REF\",\"project\":\"$PROJECT\",\"workflow\":\"$WORKFLOW\",\"repo\":\"$GH_REPO\",\"sha\":\"$SHA_SHORT\"}"
            fi
            echo "[ci-watch] Dispatched $ISSUE_REF for $PROJECT ($WORKFLOW @ $SHA_SHORT)"
            NEW_FAILURES=$((NEW_FAILURES + 1))
        else
            # Dispatch failed (e.g. active worker) — issue is queued, will be picked up later
            echo "[ci-watch] $ISSUE_REF recorded (dispatch deferred: worker busy)"
            echo "[ci-watch] dispatch.sh output: $DISPATCH_OUT"
        fi

    done < <(echo "$ALL_RUNS" | jq -c '.[]')
done

if $DRY_RUN; then
    echo "[ci-watch] DRY-RUN complete (no DB writes, no dispatches)"
elif [[ "$NEW_FAILURES" -gt 0 ]]; then
    echo "[ci-watch] $NEW_FAILURES new CI failure(s) dispatched"
else
    echo "[ci-watch] No new failures"
fi
