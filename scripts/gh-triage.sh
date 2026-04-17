#!/usr/bin/env bash
# gh-triage.sh — Accept or reject a GitHub issue from the intake queue.
# Usage: gh-triage.sh <gh-issue-number> <accept|reject> [project] [priority] [repo]
#
# On accept: marks plan_pending, kicks off plan generation.
# On reject: closes the GH issue with a polite message.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

if [[ $# -lt 2 ]]; then
    echo "Usage: gh-triage.sh <gh-issue-number> <accept|reject> [project-override] [priority] [repo]"
    echo "  gh-issue-number:  GitHub issue number"
    echo "  accept|reject:    Triage decision"
    echo "  project-override: Override auto-detected project (optional)"
    echo "  priority:         Numeric priority override (optional)"
    echo "  repo:             GitHub repo slug (optional — looked up from DB)"
    exit 1
fi

NUMBER="$1"
DECISION="$2"
PROJECT_OVERRIDE="${3:-}"
PRIORITY_OVERRIDE="${4:-}"

# Look up repo and auto-detected project from DB
DB_ROW=$(sqlite3 "$DB" "SELECT gh_repo, project, priority FROM gh_issues WHERE gh_issue_number=$NUMBER ORDER BY id DESC LIMIT 1;")
if [[ -z "$DB_ROW" ]]; then
    echo "Error: GH issue #$NUMBER not found in DB. Run gh-poll.sh first."
    exit 1
fi
REPO=$(echo "$DB_ROW" | cut -d'|' -f1)
AUTO_PROJECT=$(echo "$DB_ROW" | cut -d'|' -f2)
AUTO_PRIORITY=$(echo "$DB_ROW" | cut -d'|' -f3)

# Use overrides if provided, otherwise keep auto-detected values
PROJECT="${PROJECT_OVERRIDE:-$AUTO_PROJECT}"
PRIORITY="${PRIORITY_OVERRIDE:-$AUTO_PRIORITY}"

# Allow explicit repo override as 5th arg
REPO="${5:-$REPO}"

# Verify stage
CURRENT_STAGE=$(sqlite3 "$DB" "SELECT workflow_stage FROM gh_issues WHERE gh_issue_number=$NUMBER AND gh_repo='$REPO';")
if [[ "$CURRENT_STAGE" != "pending_triage" ]]; then
    echo "Error: Issue #$NUMBER ($REPO) is in stage '$CURRENT_STAGE', not pending_triage."
    exit 1
fi

case "$DECISION" in
accept)
    if [[ -z "$PROJECT" ]]; then
        echo "Error: project required for accept (arg 3)"
        exit 1
    fi

    # Check for pre-analyzed label — skip plan/spec generation if present
    LABELS=$(gh issue view "$NUMBER" --repo "$REPO" --json labels --jq '[.labels[].name] | join(",")' 2>/dev/null || echo "")
    if [[ "$LABELS" == *"workflow:pre-analyzed"* ]]; then
        # Save issue body as spec artifact, jump directly to spec_review
        BODY=$(sqlite3 "$DB" "SELECT body FROM gh_issues WHERE gh_issue_number=$NUMBER AND gh_repo='$REPO';")
        mkdir -p "$ROOT_DIR/artifacts/gh-specs"
        echo "$BODY" > "$ROOT_DIR/artifacts/gh-specs/GH-${NUMBER}-spec.md"
        sqlite3 "$DB" "
UPDATE gh_issues
SET workflow_stage='spec_review', project='$PROJECT', priority=$PRIORITY,
    updated_at=datetime('now')
WHERE gh_issue_number=$NUMBER AND gh_repo='$REPO';
"
        echo "Accepted GH #$NUMBER → project=$PROJECT, priority=$PRIORITY, stage=spec_review (pre-analyzed — skipped plan)"
        bash "$SCRIPT_DIR/audit-log.sh" "$AIRL_USER" "gh-triage-accept" "gh#$NUMBER" "Accepted for $PROJECT (priority $PRIORITY) — pre-analyzed, skipped to spec_review"
        exit 0
    fi

    sqlite3 "$DB" "
UPDATE gh_issues
SET workflow_stage='plan_pending', project='$PROJECT', priority=$PRIORITY,
    updated_at=datetime('now')
WHERE gh_issue_number=$NUMBER AND gh_repo='$REPO';
"
    echo "Accepted GH #$NUMBER → project=$PROJECT, priority=$PRIORITY, stage=plan_pending"
    bash "$SCRIPT_DIR/audit-log.sh" "$AIRL_USER" "gh-triage-accept" "gh#$NUMBER" "Accepted for $PROJECT (priority $PRIORITY)"
    # Kick off plan generation in the background — caller returns immediately
    bash "$SCRIPT_DIR/gh-gen-plan.sh" "$NUMBER" "$REPO" >> /tmp/gh-gen-plan-${NUMBER}.log 2>&1 &
    ;;
reject)
    sqlite3 "$DB" "
UPDATE gh_issues SET workflow_stage='rejected', updated_at=datetime('now')
WHERE gh_issue_number=$NUMBER AND gh_repo='$REPO';
"
    if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
        gh issue comment "$NUMBER" --repo "$REPO" \
            --body "Thank you for your report. After review, this issue won't be scheduled for the current cycle. Feel free to reopen or add more context if the situation changes."
        gh issue close "$NUMBER" --repo "$REPO"
    fi
    echo "Rejected GH #$NUMBER — closed on GitHub."
    bash "$SCRIPT_DIR/audit-log.sh" "$AIRL_USER" "gh-triage-reject" "gh#$NUMBER" "Rejected and closed"
    ;;
*)
    echo "Error: decision must be 'accept' or 'reject'"
    exit 1
    ;;
esac
