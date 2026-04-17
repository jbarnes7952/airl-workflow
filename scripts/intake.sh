#!/usr/bin/env bash
# Intake a requirement spec and create linked issues in the queue
# Usage: intake.sh <spec-file-or-string> [--project PROJECT] [--priority N]
#
# If a file path is given, the spec is read from the file.
# If a string is given (no file exists at that path), it's treated as inline text.
#
# Creates a spec artifact in artifacts/specs/ and one or more issues.
# Issues can be pre-created (with --issues flag) or left for the Supervisor
# to decompose interactively.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

PROJECT=""
PRIORITY=""
SPEC_INPUT=""
ISSUES=()

# Parse args
while [[ $# -gt 0 ]]; do
    case "$1" in
        --project) PROJECT="$2"; shift 2 ;;
        --priority) PRIORITY="$2"; shift 2 ;;
        --issue)
            # --issue "title" can be repeated for multiple issues
            ISSUES+=("$2"); shift 2 ;;
        *)
            SPEC_INPUT="$1"; shift ;;
    esac
done

if [[ -z "$SPEC_INPUT" ]]; then
    echo "Usage: intake.sh <spec-file-or-string> [--project PROJECT] [--priority N] [--issue TITLE ...]"
    echo ""
    echo "  spec-file-or-string: Path to a .md file, or inline spec text"
    echo "  --project:           Target project (optional — Supervisor will determine if omitted)"
    echo "  --priority:          Priority (optional — AIRL defaults to 10, others to 50)"
    echo "  --issue:             Pre-decomposed issue title (repeatable)"
    echo ""
    echo "Examples:"
    echo "  intake.sh ~/Downloads/tls-spec.md --project airline"
    echo "  intake.sh ~/Downloads/big-spec.md --issue 'Add TLS handshake' --issue 'Add cert validation'"
    echo "  intake.sh 'Fix typo in CairLI README' --project CairLI"
    exit 1
fi

# Read spec content
if [[ -f "$SPEC_INPUT" ]]; then
    SPEC_CONTENT=$(cat "$SPEC_INPUT")
    SPEC_SOURCE="$SPEC_INPUT"
else
    SPEC_CONTENT="$SPEC_INPUT"
    SPEC_SOURCE="(inline)"
fi

# Generate spec ID using DB sequence (no race conditions)
YEAR=$(date +%Y)
SPEC_DIR="$ROOT_DIR/artifacts/specs"
mkdir -p "$SPEC_DIR"
NEXT_ID=$(db_exec "$DB" "UPDATE id_sequences SET next_value=next_value+1 WHERE sequence_name='SPEC' AND user_id='$AIRL_USER' RETURNING next_value;")
SPEC_ID=$(printf "SPEC-%s-%s-%03d" "$AIRL_USER" "$YEAR" "$NEXT_ID")

# Write spec artifact
cat > "$SPEC_DIR/$SPEC_ID.md" << EOF
# Intake Spec: $SPEC_ID

| Field | Value |
|-------|-------|
| spec_id | $SPEC_ID |
| source | $SPEC_SOURCE |
| project | ${PROJECT:-_(to be determined by Supervisor)_} |
| priority | ${PRIORITY:-_(default)_} |
| intake_at | $(date -Iseconds) |
| status | pending_decomposition |

## Spec Content

$SPEC_CONTENT

## Decomposed Issues

$(if [[ ${#ISSUES[@]} -gt 0 ]]; then
    for issue in "${ISSUES[@]}"; do
        echo "- [ ] $issue"
    done
else
    echo "_(Supervisor will decompose this spec into issues)_"
fi)
EOF

# If issues were pre-specified, create them in the queue
CREATED_ISSUES=""
if [[ ${#ISSUES[@]} -gt 0 && -n "$PROJECT" ]]; then
    for issue_title in "${ISSUES[@]}"; do
        # Generate issue ref from spec ID (per-user to avoid cross-user collisions)
        ISSUE_NUM=$(db_exec "$DB" "SELECT COALESCE(MAX(CAST(SUBSTR(issue_ref, 7) AS INTEGER)), 0) + 1 FROM issue_queue WHERE creator_id='$AIRL_USER';")
        ISSUE_REF=$(printf "issue-%03d" "$ISSUE_NUM")

        # Determine priority
        if [[ -n "$PRIORITY" ]]; then
            P="$PRIORITY"
        elif [[ "$PROJECT" == "AIRL" ]]; then
            P=10
        else
            P=50
        fi

        db_exec "$DB" "INSERT INTO issue_queue (project, issue_ref, creator_id, title, priority) VALUES ('$PROJECT', '$ISSUE_REF', '$AIRL_USER', '$issue_title', $P);"
        CREATED_ISSUES="$CREATED_ISSUES\n  - $ISSUE_REF: $issue_title (priority $P)"
    done
fi

# Audit
bash "$SCRIPT_DIR/audit-log.sh" "user" "intake" "$SPEC_ID" "Spec ingested from $SPEC_SOURCE${PROJECT:+ (project: $PROJECT)}" 2>/dev/null || true

if [[ ${#ISSUES[@]} -gt 0 ]]; then
    _ISSUES_NL=$(printf '%s\n' "${ISSUES[@]}")
    bash "$SCRIPT_DIR/hooks/post-intake.sh" "$SPEC_ID" "${PROJECT:-unknown}" "$_ISSUES_NL" 2>/dev/null || true
fi

echo "=== Spec Intake: $SPEC_ID ==="
echo "Source:   $SPEC_SOURCE"
echo "Project:  ${PROJECT:-to be determined}"
echo "Artifact: $SPEC_DIR/$SPEC_ID.md"

if [[ -n "$CREATED_ISSUES" ]]; then
    echo ""
    echo "Issues created:"
    echo -e "$CREATED_ISSUES"
    echo ""
    echo "Supervisor can dispatch these: bash scripts/query.sh issue-queue"
else
    echo ""
    echo "No issues pre-created. Supervisor should:"
    echo "  1. Read the spec: $SPEC_DIR/$SPEC_ID.md"
    echo "  2. Decompose into issues"
    echo "  3. Dispatch each issue"
fi
