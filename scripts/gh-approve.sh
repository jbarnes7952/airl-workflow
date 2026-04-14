#!/usr/bin/env bash
# gh-approve.sh — Advance a GH issue through the approval pipeline.
# Called by gh-poll.sh when an /approve comment is detected.
#
# Usage: gh-approve.sh <plan|spec> <gh-issue-number> [repo]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
SPECS_DIR="$ROOT_DIR/artifacts/gh-specs"
source "$SCRIPT_DIR/lib/user.sh"

if [[ $# -lt 2 ]]; then
    echo "Usage: gh-approve.sh <plan|spec> <gh-issue-number> [repo]"
    exit 1
fi

STAGE="$1"
NUMBER="$2"
REPO="${3:-$(sqlite3 "$DB" "SELECT gh_repo FROM gh_issues WHERE gh_issue_number=$2 ORDER BY id DESC LIMIT 1;" 2>/dev/null || true)}"
DECISION="${4:-approve}"

if [[ -z "$REPO" ]]; then
    echo "Error: repo not found for issue #$NUMBER — run gh-poll.sh first"
    exit 1
fi

PROJECT=$(sqlite3 "$DB" "SELECT COALESCE(project,'') FROM gh_issues WHERE gh_issue_number=$NUMBER AND gh_repo='$REPO';")
CURRENT_STAGE=$(sqlite3 "$DB" "SELECT workflow_stage FROM gh_issues WHERE gh_issue_number=$NUMBER AND gh_repo='$REPO';")

case "$STAGE" in
plan)
    if [[ "$CURRENT_STAGE" != "plan_review" ]]; then
        echo "Warning: issue #$NUMBER is in stage '$CURRENT_STAGE', not plan_review — skipping"
        exit 0
    fi
    if [[ "$DECISION" == "reject" ]]; then
        sqlite3 "$DB" "UPDATE gh_issues SET workflow_stage='rejected', updated_at=datetime('now')
                       WHERE gh_issue_number=$NUMBER AND gh_repo='$REPO';"
        if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
            gh issue comment "$NUMBER" --repo "$REPO" \
                --body "After reviewing the plan, this issue has been declined for the current cycle. Feel free to reopen with additional context."
            gh issue close "$NUMBER" --repo "$REPO"
        fi
        echo "[gh-approve] Plan rejected for #$NUMBER — closed on GitHub."
        bash "$SCRIPT_DIR/audit-log.sh" "$AIRL_USER" "gh-plan-rejected" "gh#$NUMBER" "Plan rejected and closed"
        exit 0
    fi
    sqlite3 "$DB" "
UPDATE gh_issues SET workflow_stage='spec_pending', updated_at=datetime('now')
WHERE gh_issue_number=$NUMBER AND gh_repo='$REPO';
"
    echo "[gh-approve] Plan approved for #$NUMBER → spec_pending"
    bash "$SCRIPT_DIR/audit-log.sh" "$AIRL_USER" "gh-plan-approved" "gh#$NUMBER" "Plan approved via /approve plan comment"
    bash "$SCRIPT_DIR/gh-gen-spec.sh" "$NUMBER" "$REPO"
    ;;

spec)
    if [[ "$CURRENT_STAGE" != "spec_review" ]]; then
        echo "Warning: issue #$NUMBER is in stage '$CURRENT_STAGE', not spec_review — skipping"
        exit 0
    fi
    if [[ "$DECISION" == "reject" ]]; then
        sqlite3 "$DB" "UPDATE gh_issues SET workflow_stage='rejected', updated_at=datetime('now')
                       WHERE gh_issue_number=$NUMBER AND gh_repo='$REPO';"
        if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
            gh issue comment "$NUMBER" --repo "$REPO" \
                --body "After reviewing the spec, this issue has been declined for the current cycle. Feel free to reopen with additional context."
            gh issue close "$NUMBER" --repo "$REPO"
        fi
        echo "[gh-approve] Spec rejected for #$NUMBER — closed on GitHub."
        bash "$SCRIPT_DIR/audit-log.sh" "$AIRL_USER" "gh-spec-rejected" "gh#$NUMBER" "Spec rejected and closed"
        exit 0
    fi
    if [[ -z "$PROJECT" ]]; then
        echo "Error: no project set for issue #$NUMBER"
        exit 1
    fi

    SPEC_FILE="$SPECS_DIR/GH-${NUMBER}-spec.md"
    if [[ ! -f "$SPEC_FILE" ]]; then
        echo "Error: spec file not found: $SPEC_FILE"
        exit 1
    fi

    # Parse decomposed issues from spec (lines matching "Title:" or "- **" patterns)
    # Extract issue titles from the "Decomposed issues" section
    ISSUE_TITLES=$(python3 - "$SPEC_FILE" <<'EOF'
import sys, re

with open(sys.argv[1]) as f:
    content = f.read()

# Find the decomposed issues section
section = re.search(r'(?i)decomposed issues?.*?\n(.*?)(?:\n## |\Z)', content, re.DOTALL)
if not section:
    # Fallback: look for numbered items
    section = re.search(r'1\.\s+\*\*Title\*\*.*?\Z', content, re.DOTALL)

titles = []
if section:
    text = section.group(1) if section.lastindex else content
    # Extract "Title" lines from spec format
    for m in re.finditer(r'\*\*Title\*\*[:\s]+(.+)', text):
        titles.append(m.group(1).strip())
    # Or numbered list items
    if not titles:
        for m in re.finditer(r'^\d+\.\s+(.+)', text, re.MULTILINE):
            t = m.group(1).strip().lstrip('*').strip()
            if len(t) > 10:
                titles.append(t)

# Fallback: use first heading after ## Spec
if not titles:
    for m in re.finditer(r'^#{2,3}\s+(?!Spec|Scope|Files|Test|Dep)(.+)', content, re.MULTILINE):
        titles.append(m.group(1).strip())
        if len(titles) >= 3:
            break

# Last resort: single issue from title
if not titles:
    titles = ['Implement changes as described in spec']

for t in titles[:5]:
    print(t)
EOF
)

    if [[ -z "$ISSUE_TITLES" ]]; then
        TITLE=$(sqlite3 "$DB" "SELECT title FROM gh_issues WHERE gh_issue_number=$NUMBER AND gh_repo='$REPO';")
        ISSUE_TITLES="$TITLE"
    fi

    # Run intake.sh to record the spec
    INTAKE_ARGS=("$SPEC_FILE" "--project" "$PROJECT")
    while IFS= read -r issue_title; do
        [[ -z "$issue_title" ]] && continue
        INTAKE_ARGS+=("--issue" "$issue_title")
    done <<< "$ISSUE_TITLES"

    bash "$SCRIPT_DIR/intake.sh" "${INTAKE_ARGS[@]}"

    # Get the first assigned issue_ref from the DB (most recently created for this project)
    FIRST_ISSUE_REF=$(sqlite3 "$DB" \
        "SELECT issue_ref FROM issue_queue WHERE project='$PROJECT' AND creator_id='$AIRL_USER' ORDER BY id DESC LIMIT 1;")

    sqlite3 "$DB" "
UPDATE gh_issues
SET workflow_stage='dispatched', issue_ref='$FIRST_ISSUE_REF', updated_at=datetime('now')
WHERE gh_issue_number=$NUMBER AND gh_repo='$REPO';
"
    echo "[gh-approve] Spec approved for #$NUMBER → dispatched as $FIRST_ISSUE_REF"
    bash "$SCRIPT_DIR/audit-log.sh" "$AIRL_USER" "gh-spec-approved" "gh#$NUMBER" "Spec approved, dispatched as $FIRST_ISSUE_REF"

    # Post confirmation comment to GH
    if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
        gh issue comment "$NUMBER" --repo "$REPO" \
            --body "✅ Spec approved — dispatched as \`$FIRST_ISSUE_REF\` for project \`$PROJECT\`. Implementation will begin automatically when a worker becomes available." \
            >/dev/null 2>&1 || true
        gh issue edit "$NUMBER" --repo "$REPO" --add-label "workflow:in-progress" >/dev/null 2>&1 || true
    fi
    ;;

*)
    echo "Error: stage must be 'plan' or 'spec'"
    exit 1
    ;;
esac
