#!/usr/bin/env bash
# Initialize or reset the workflow SQLite database
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB_PATH="$ROOT_DIR/db/workflow.db"
SCHEMA_PATH="$ROOT_DIR/db/schema.sql"

if [[ "${1:-}" == "--reset" ]]; then
    echo "Resetting database..."
    rm -f "$DB_PATH" "$DB_PATH-journal" "$DB_PATH-wal"
fi

if [[ -f "$DB_PATH" ]]; then
    echo "Database already exists at $DB_PATH"
    echo "Use --reset to recreate from schema."
    exit 0
fi

echo "Creating database from schema..."
sqlite3 "$DB_PATH" < "$SCHEMA_PATH"
echo "Database initialized at $DB_PATH"

# Verify
COUNT=$(sqlite3 "$DB_PATH" "SELECT COUNT(*) FROM agents;")
echo "Seeded $COUNT agents."
