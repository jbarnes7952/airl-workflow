#!/usr/bin/env bash
# Initialize or reset the workflow SQLite database
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB_PATH="$ROOT_DIR/db/workflow.db"
DB="$DB_PATH"
SCHEMA_PATH="$ROOT_DIR/db/schema.sql"

if [[ "${1:-}" == "--reset" ]]; then
    echo "Resetting database..."
    rm -f "$DB_PATH" "$DB_PATH-journal" "$DB_PATH-wal"
fi

if [[ -f "$DB_PATH" ]]; then
    echo "Database already exists at $DB_PATH"
    echo "Use --reset to recreate from schema."
    # Run multi-user migration if not already applied
    if ! sqlite3 "$DB" "SELECT user_id FROM agents LIMIT 1;" &>/dev/null; then
        echo "Applying multi-user migration..."
        sqlite3 "$DB" < "$SCRIPT_DIR/../db/migrations/001-multiuser.sql"
        # Seed sequences from current artifact counts (idempotent)
        SUB_COUNT=$(find "$ROOT_DIR/artifacts/submissions" -name "SUB-*.md" 2>/dev/null | wc -l)
        ESC_COUNT=$(find "$ROOT_DIR/artifacts/escalations" -name "ESC-*.md" 2>/dev/null | wc -l)
        REQ_COUNT=$(find "$ROOT_DIR/artifacts/req-specs"   -name "REQ-*.md" 2>/dev/null | wc -l)
        APPROVE_COUNT=$(sqlite3 "$DB" "SELECT COUNT(*) FROM approval_specs WHERE user_id='default';")
        SPEC_COUNT=$(find "$ROOT_DIR/artifacts/specs"      -name "SPEC-*.md" 2>/dev/null | wc -l)
        # Set sequences to existing artifact count (next call will return count+1)
        sqlite3 "$DB" "
UPDATE id_sequences SET next_value=$SUB_COUNT     WHERE sequence_name='SUB'     AND user_id='default' AND next_value=0;
UPDATE id_sequences SET next_value=$ESC_COUNT     WHERE sequence_name='ESC'     AND user_id='default' AND next_value=0;
UPDATE id_sequences SET next_value=$REQ_COUNT     WHERE sequence_name='REQ'     AND user_id='default' AND next_value=0;
UPDATE id_sequences SET next_value=$APPROVE_COUNT WHERE sequence_name='APPROVE' AND user_id='default' AND next_value=0;
UPDATE id_sequences SET next_value=$SPEC_COUNT    WHERE sequence_name='SPEC'    AND user_id='default' AND next_value=0;
"
        echo "Multi-user migration applied."
    fi
    # Apply 002-multihost if not yet applied
    if ! sqlite3 "$DB" "SELECT version FROM schema_migrations WHERE version='002-multihost';" 2>/dev/null | grep -q '002-multihost'; then
        echo "Applying 002-multihost migration..."
        sqlite3 "$DB" "PRAGMA journal_mode=DELETE;"
        rm -f "${DB}-wal" "${DB}-shm"
        sqlite3 "$DB" < "$SCRIPT_DIR/../db/migrations/002-multihost.sql"
        echo "002-multihost migration applied."
    fi
    # ── Migration 003: verify jobs ──────────────────────────────────────────────
    COL_JOB_TYPE=$(sqlite3 "$DB" "SELECT COUNT(*) FROM pragma_table_info('issue_queue') WHERE name='job_type';")
    if [[ "$COL_JOB_TYPE" -eq 0 ]]; then
        echo "Applying migration 003-verify-jobs..."
        sqlite3 "$DB" < "$SCRIPT_DIR/../db/migrations/003-verify-jobs.sql"
        echo "Migration 003 applied."
    else
        echo "Migration 003 already applied."
    fi
    exit 0
fi

echo "Creating database from schema..."
sqlite3 "$DB_PATH" < "$SCHEMA_PATH"
echo "Database initialized at $DB_PATH"

# Verify
COUNT=$(sqlite3 "$DB_PATH" "SELECT COUNT(*) FROM agents;")
echo "Seeded $COUNT agents."
