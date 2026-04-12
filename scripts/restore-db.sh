#!/usr/bin/env bash
# Restore the workflow SQLite database from a backup.
# Usage: restore-db.sh [backup-file] --confirm
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
BACKUP_DIR="$ROOT_DIR/db/backups"

CONFIRM=0
BACKUP_FILE=""
for arg in "$@"; do
    if [[ "$arg" == "--confirm" ]]; then
        CONFIRM=1
    elif [[ -z "$BACKUP_FILE" ]]; then
        BACKUP_FILE="$arg"
    fi
done

# If no backup file specified, list available backups and prompt
if [[ -z "$BACKUP_FILE" ]]; then
    BACKUPS=()
    while IFS= read -r f; do
        BACKUPS+=("$f")
    done < <(ls -1t "$BACKUP_DIR"/workflow-*.db 2>/dev/null)

    if [[ ${#BACKUPS[@]} -eq 0 ]]; then
        echo "No backups found in $BACKUP_DIR" >&2
        exit 1
    fi

    echo "Available backups (newest first):"
    for i in "${!BACKUPS[@]}"; do
        SIZE=$(stat --printf='%s' "${BACKUPS[$i]}" 2>/dev/null || stat -f '%z' "${BACKUPS[$i]}" 2>/dev/null || echo "?")
        echo "  [$i] $(basename "${BACKUPS[$i]}") (${SIZE} bytes)"
    done

    echo ""
    echo "Usage: restore-db.sh <backup-file> --confirm"
    exit 0
fi

# Validate the backup file exists
if [[ ! -f "$BACKUP_FILE" ]]; then
    # Try as a basename in the backups dir
    if [[ -f "$BACKUP_DIR/$BACKUP_FILE" ]]; then
        BACKUP_FILE="$BACKUP_DIR/$BACKUP_FILE"
    else
        echo "ERROR: Backup file not found: $BACKUP_FILE" >&2
        exit 1
    fi
fi

# Validate it's a valid SQLite database
if ! sqlite3 "$BACKUP_FILE" "PRAGMA integrity_check;" >/dev/null 2>&1; then
    echo "ERROR: $BACKUP_FILE is not a valid SQLite database or failed integrity check." >&2
    exit 1
fi

echo "Backup file: $BACKUP_FILE"
echo "Integrity check: OK"

# Require --confirm
if [[ "$CONFIRM" -eq 0 ]]; then
    echo ""
    echo "This will OVERWRITE the current database at $DB"
    echo "Re-run with --confirm to proceed:"
    echo "  restore-db.sh $BACKUP_FILE --confirm"
    exit 1
fi

# Back up current DB before overwriting (if it exists)
if [[ -f "$DB" ]]; then
    echo "Backing up current database before restore..."
    bash "$SCRIPT_DIR/backup-db.sh"
fi

# Restore
cp "$BACKUP_FILE" "$DB"
rm -f "${DB}-journal" "${DB}-wal" "${DB}-shm"

echo "Restored: $BACKUP_FILE → $DB"

# Print row counts for verification
echo ""
echo "Row counts:"
for TABLE in agents issue_queue approval_specs; do
    COUNT=$(sqlite3 "$DB" "SELECT COUNT(*) FROM $TABLE;" 2>/dev/null || echo "N/A")
    echo "  $TABLE: $COUNT"
done
