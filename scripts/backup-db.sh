#!/usr/bin/env bash
# Create a hot backup of the workflow SQLite database.
# Uses sqlite3 .backup which is safe for concurrent access.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
BACKUP_DIR="$ROOT_DIR/db/backups"
MAX_BACKUPS=20

if [[ ! -f "$DB" ]]; then
    echo "No database found at $DB — nothing to back up." >&2
    exit 1
fi

mkdir -p "$BACKUP_DIR"

TIMESTAMP=$(date +%Y-%m-%d-%H%M%S)
DEST="$BACKUP_DIR/workflow-${TIMESTAMP}.db"

if ! sqlite3 "$DB" ".backup '$DEST'"; then
    echo "ERROR: backup failed." >&2
    exit 1
fi

echo "Backup saved: $DEST"

# Rotate: keep only the most recent $MAX_BACKUPS
BACKUPS=()
while IFS= read -r f; do
    BACKUPS+=("$f")
done < <(ls -1t "$BACKUP_DIR"/workflow-*.db 2>/dev/null)

if [[ ${#BACKUPS[@]} -gt $MAX_BACKUPS ]]; then
    for (( i=MAX_BACKUPS; i<${#BACKUPS[@]}; i++ )); do
        rm -f "${BACKUPS[$i]}"
        echo "Rotated out: ${BACKUPS[$i]}"
    done
fi
