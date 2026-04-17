#!/usr/bin/env bash
# gh-poll.sh — Poll all AIRL ecosystem GitHub repos for new issues and approvals.
# Called from director-poll.sh each cycle.
#
# Requires: gh CLI authenticated (gh auth status)
# Repo list: scripts/lib/gh-repos.sh (PROJECT:owner/repo pairs)
#
# For each repo: ingest new open issues → pending_triage
# For plan_review issues: watch for /approve plan → advance to spec
# For spec_review issues: watch for /approve spec → dispatch
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"
source "$SCRIPT_DIR/lib/gh-repos.sh"

GH_TIMEOUT="${GH_TIMEOUT:-15}"

# ── Concurrency guard: only one gh-poll.sh at a time ───────────────────────
_POLL_LOCK="/tmp/.gh-poll-run-${UID:-$(id -u)}.lock"
exec 8>"$_POLL_LOCK"
if ! flock -n 8; then
    echo "[gh-poll] Another gh-poll.sh is still running, skipping"
    exit 0
fi

# ── Safety: abort if too many gh processes are already running ──────────────
MAX_GH_PROCS="${MAX_GH_PROCS:-30}"
_gh_count=$(pgrep -cu "$(id -u)" -f 'gh (issue|repo|api)' 2>/dev/null || echo 0)
if [[ "$_gh_count" -ge "$MAX_GH_PROCS" ]]; then
    echo "[gh-poll] ABORT: $_gh_count gh processes running (limit $MAX_GH_PROCS)"
    exit 1
fi

if ! command -v gh >/dev/null 2>&1; then
    exit 0
fi

if ! timeout "$GH_TIMEOUT" gh auth status >/dev/null 2>&1; then
    exit 0
fi

# Cache which repos actually exist on GitHub (refreshed hourly).
_REPO_CACHE="/tmp/.gh-repo-cache-${UID:-$(id -u)}"
if [[ ! -f "$_REPO_CACHE" \
      || $(( $(date +%s) - $(stat -c %Y "$_REPO_CACHE" 2>/dev/null || echo 0) )) -ge 3600 ]]; then
    : > "$_REPO_CACHE"
    for _entry in "${GH_ECOSYSTEM_REPOS[@]}"; do
        _repo="${_entry#*:}"
        if timeout "$GH_TIMEOUT" gh repo view "$_repo" >/dev/null 2>&1; then
            echo "$_repo" >> "$_REPO_CACHE"
        fi
    done
fi
declare -A _VALID_REPOS
while IFS= read -r _r; do _VALID_REPOS["$_r"]=1; done < "$_REPO_CACHE"

if [[ ${#GH_ECOSYSTEM_REPOS[@]} -eq 0 ]]; then
    echo "[gh-poll] No repos configured"
    exit 0
fi

NEW=0
UPDATED=0

# ── Per-repo: ingest new issues ──────────────────────────────────────────────

for entry in "${GH_ECOSYSTEM_REPOS[@]}"; do
    PROJECT="${entry%%:*}"
    REPO="${entry#*:}"

    # Skip repos not in the validated cache
    if [[ -z "${_VALID_REPOS[$REPO]:-}" ]]; then
        continue
    fi

    PRIORITY="${GH_PRIORITY[$PROJECT]:-50}"

    while IFS= read -r issue_json; do
        number=$(echo "$issue_json" | python3 -c "import sys,json; print(json.load(sys.stdin)['number'])")
        title=$(echo "$issue_json"  | python3 -c "import sys,json; print(json.load(sys.stdin)['title'])"           | sed "s/'/''/g")
        body=$(echo "$issue_json"   | python3 -c "import sys,json; print(json.load(sys.stdin).get('body') or '')"  | sed "s/'/''/g")
        url=$(echo "$issue_json"    | python3 -c "import sys,json; print(json.load(sys.stdin)['url'])")

        exists=$(db_exec "$DB" "SELECT COUNT(*) FROM gh_issues WHERE gh_issue_number=$number AND gh_repo='$REPO';")
        [[ "$exists" -gt 0 ]] && continue

        # Describe any embedded images
        image_desc=""
        if echo "$body" | grep -q '!\['; then
            image_desc=$(echo "$body" | \
                grep -oP '!\[.*?\]\(\K[^)]+' | head -3 | while read -r img_url; do
                    echo "Image: $(claude --print "Describe this image briefly for a developer triage queue: $img_url" 2>/dev/null || echo '(image present)')"
                done | paste -sd'; ' -)
            image_desc=$(echo "$image_desc" | sed "s/'/''/g")
        fi

        db_exec "$DB" "
INSERT OR IGNORE INTO gh_issues
    (gh_issue_number, gh_repo, gh_url, title, body, image_desc,
     workflow_stage, project, priority, creator_id)
VALUES
    ($number, '$REPO', '$url', '$title', '$body', '$image_desc',
     'pending_triage', '$PROJECT', $PRIORITY, '$AIRL_USER');
"
        echo "[gh-poll] New issue $REPO#$number ($PROJECT): $title"
        bash "$SCRIPT_DIR/audit-log.sh" "$GH_ACTOR" "gh-intake" "gh#$number" "New issue from $REPO: $title"
        NEW=$((NEW + 1))
    done < <(timeout "$GH_TIMEOUT" gh issue list --repo "$REPO" --state open \
                --json number,title,body,url --limit 100 2>/dev/null | \
             python3 -c "import sys,json; [print(json.dumps(i)) for i in json.load(sys.stdin)]" \
             2>/dev/null || true)
done

# ── plan_pending → atomic claim + trigger generation ────────────────────────

while IFS='|' read -r number repo; do
    CLAIMED=$(db_exec "$DB" "
    UPDATE gh_issues
    SET processing_by='${AIRL_AGENT_ID:-director:workflow:${AIRL_USER}:01}',
        processing_since=datetime('now')
    WHERE gh_issue_number=$number AND gh_repo='$repo'
      AND workflow_stage='plan_pending'
      AND (processing_by IS NULL
           OR datetime(processing_since) < datetime('now', '-${GH_LOCK_TIMEOUT_MINUTES:-10} minutes'));
    SELECT changes();
    ")
    if [[ "${CLAIMED:-0}" != "1" ]]; then continue; fi
    bash "$SCRIPT_DIR/gh-gen-plan.sh" "$number" "$repo" \
        "${AIRL_AGENT_ID:-director:workflow:${AIRL_USER}:01}" \
        >> /tmp/gh-gen-plan-${number}.log 2>&1 &
done < <(db_exec "$DB" "SELECT gh_issue_number, gh_repo FROM gh_issues WHERE workflow_stage='plan_pending';")

# ── spec_pending → atomic claim + trigger generation ────────────────────────

while IFS='|' read -r number repo; do
    CLAIMED=$(db_exec "$DB" "
    UPDATE gh_issues
    SET processing_by='${AIRL_AGENT_ID:-director:workflow:${AIRL_USER}:01}',
        processing_since=datetime('now')
    WHERE gh_issue_number=$number AND gh_repo='$repo'
      AND workflow_stage='spec_pending'
      AND (processing_by IS NULL
           OR datetime(processing_since) < datetime('now', '-${GH_LOCK_TIMEOUT_MINUTES:-10} minutes'));
    SELECT changes();
    ")
    if [[ "${CLAIMED:-0}" != "1" ]]; then continue; fi
    bash "$SCRIPT_DIR/gh-gen-spec.sh" "$number" "$repo" \
        "${AIRL_AGENT_ID:-director:workflow:${AIRL_USER}:01}" \
        >> /tmp/gh-gen-spec-${number}.log 2>&1 &
done < <(db_exec "$DB" "SELECT gh_issue_number, gh_repo FROM gh_issues WHERE workflow_stage='spec_pending';")

[[ $((NEW + UPDATED)) -gt 0 ]] && echo "[gh-poll] Done. New: $NEW, Updated: $UPDATED"
exit 0
