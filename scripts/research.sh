#!/usr/bin/env bash
# Store a Researcher's output as a durable artifact.
# Usage: research.sh <content-or-file-path> [--researcher-id ID] [--requirement SUMMARY]
#
# If a file path is given, content is read from the file.
# If a string is given (no file exists at that path), it's treated as inline content.
#
# Writes artifact to artifacts/research/RESEARCH-{user}-{year}-{NNN}.md
# Prints artifact path to stdout.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

CONTENT_INPUT=""
RESEARCHER_ID=""
REQUIREMENT_SUMMARY="(unspecified)"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --researcher-id) RESEARCHER_ID="$2"; shift 2 ;;
        --requirement)   REQUIREMENT_SUMMARY="$2"; shift 2 ;;
        *) CONTENT_INPUT="$1"; shift ;;
    esac
done

if [[ -z "$CONTENT_INPUT" ]]; then
    echo "Usage: research.sh <content-or-file-path> [--researcher-id ID] [--requirement SUMMARY]" >&2
    exit 1
fi

# Read content
if [[ -f "$CONTENT_INPUT" ]]; then
    CONTENT=$(cat "$CONTENT_INPUT")
    CONTENT_SOURCE="$CONTENT_INPUT"
else
    CONTENT="$CONTENT_INPUT"
    CONTENT_SOURCE="(inline)"
fi

# Generate artifact ID using DB sequence (atomic, no race conditions)
YEAR=$(date +%Y)
RESEARCH_DIR="$ROOT_DIR/artifacts/research"
mkdir -p "$RESEARCH_DIR"

# Seed sequence if not present, then atomically increment
sqlite3 "$DB" "INSERT OR IGNORE INTO id_sequences (sequence_name, user_id, next_value) VALUES ('RESEARCH', '$AIRL_USER', 0);"
NEXT_ID=$(sqlite3 "$DB" "UPDATE id_sequences SET next_value=next_value+1 WHERE sequence_name='RESEARCH' AND user_id='$AIRL_USER' RETURNING next_value;")
RESEARCH_ID=$(printf "RESEARCH-%s-%s-%03d" "$AIRL_USER" "$YEAR" "$NEXT_ID")

ARTIFACT_PATH="$RESEARCH_DIR/$RESEARCH_ID.md"

# Write artifact
cat > "$ARTIFACT_PATH" << EOF
$CONTENT
EOF

# Audit
ACTOR="${RESEARCHER_ID:-researcher}"
bash "$SCRIPT_DIR/audit-log.sh" "$ACTOR" "research" "$RESEARCH_ID" "Research output stored from $CONTENT_SOURCE (requirement: $REQUIREMENT_SUMMARY)" 2>/dev/null || true

echo "=== Research Output Stored: $RESEARCH_ID ==="
echo "Researcher: ${RESEARCHER_ID:-(unregistered)}"
echo "Requirement: $REQUIREMENT_SUMMARY"
echo "Artifact: $ARTIFACT_PATH"
