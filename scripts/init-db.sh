#!/usr/bin/env bash
# Initialize or reset the workflow SQLite database
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB_PATH="$ROOT_DIR/db/workflow.db"
DB="$DB_PATH"
SCHEMA_PATH="$ROOT_DIR/db/schema.sql"

FORCE=0
for arg in "$@"; do
    [[ "$arg" == "--force" ]] && FORCE=1
done

if [[ "${1:-}" == "--reset" ]]; then
    # Guard: refuse to wipe a DB that has real data unless --force is also passed
    if [[ -f "$DB_PATH" && "$FORCE" -eq 0 ]]; then
        ISSUE_COUNT=$(sqlite3 "$DB_PATH" "SELECT COUNT(*) FROM issue_queue;" 2>/dev/null || echo 0)
        AGENT_COUNT=$(sqlite3 "$DB_PATH" "SELECT COUNT(*) FROM agents WHERE status='active';" 2>/dev/null || echo 0)
        if [[ "$ISSUE_COUNT" -gt 0 || "$AGENT_COUNT" -gt 0 ]]; then
            echo "ERROR: DB has live data ($ISSUE_COUNT issues, $AGENT_COUNT active agents)." >&2
            echo "       Pass --force to wipe anyway: init-db.sh --reset --force" >&2
            exit 1
        fi
    fi
    # Auto-backup before destructive reset
    if [[ -f "$DB_PATH" ]]; then
        echo "Creating backup before reset..."
        bash "$SCRIPT_DIR/backup-db.sh" || echo "WARNING: backup failed, proceeding with reset anyway." >&2
    fi
    echo "Resetting database..."
    rm -f "$DB_PATH" "$DB_PATH-journal"
fi

if [[ -f "$DB_PATH" ]]; then
    echo "Database already exists at $DB_PATH"
    echo "Use --reset to recreate from schema."
    # Enforce WAL mode + busy_timeout on existing databases
    sqlite3 "$DB" "PRAGMA journal_mode=WAL; PRAGMA busy_timeout=5000;"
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
    # ── Migration 005: gh_issues table ─────────────────────────────────────────
    GH_TABLE=$(sqlite3 "$DB" "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='gh_issues';")
    if [[ "$GH_TABLE" -eq 0 ]]; then
        echo "Applying migration 005-gh-issues..."
        sqlite3 "$DB" "
CREATE TABLE IF NOT EXISTS gh_issues (
    id              INTEGER PRIMARY KEY AUTOINCREMENT,
    gh_issue_number INTEGER NOT NULL,
    gh_repo         TEXT NOT NULL,
    gh_url          TEXT NOT NULL,
    title           TEXT NOT NULL,
    body            TEXT NOT NULL,
    image_desc      TEXT,
    workflow_stage  TEXT NOT NULL DEFAULT 'pending_triage'
        CHECK (workflow_stage IN (
            'pending_triage','rejected','plan_pending','plan_review',
            'spec_pending','spec_review','dispatched','in_progress',
            'completed','cancelled'
        )),
    project         TEXT,
    priority        INTEGER DEFAULT 50,
    issue_ref       TEXT,
    plan_comment_id TEXT,
    spec_comment_id TEXT,
    creator_id      TEXT NOT NULL DEFAULT 'default',
    created_at      TEXT NOT NULL DEFAULT (datetime('now')),
    updated_at      TEXT NOT NULL DEFAULT (datetime('now')),
    UNIQUE (gh_issue_number, gh_repo)
);
INSERT OR IGNORE INTO schema_migrations (version) VALUES ('005-gh-issues');
"
        echo "Migration 005 applied."
    else
        echo "Migration 005 already applied."
    fi
    # ── Migration 004: ci_failures table ────────────────────────────────────────
    CI_TABLE=$(sqlite3 "$DB" "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='ci_failures';")
    if [[ "$CI_TABLE" -eq 0 ]]; then
        echo "Applying migration 004-ci-failures..."
        sqlite3 "$DB" "
CREATE TABLE IF NOT EXISTS ci_failures (
    id            INTEGER PRIMARY KEY AUTOINCREMENT,
    repo          TEXT NOT NULL,
    run_id        TEXT NOT NULL,
    head_sha      TEXT NOT NULL,
    workflow      TEXT NOT NULL,
    conclusion    TEXT NOT NULL,
    issue_ref     TEXT,
    log_path      TEXT,
    detected_at   TEXT NOT NULL DEFAULT (datetime('now')),
    dispatched_at TEXT,
    UNIQUE(repo, run_id)
);
INSERT OR IGNORE INTO schema_migrations (version) VALUES ('004-ci-failures');
"
        echo "Migration 004 applied."
    else
        echo "Migration 004 already applied."
    fi
    # ── Migration 006: director role + parent_identity ──────────────────────────
    # SQLite can't alter CHECK constraints — must recreate the agents table.
    HAS_DIRECTOR=$(sqlite3 "$DB" "SELECT instr(sql,'director') FROM sqlite_master WHERE type='table' AND name='agents';" 2>/dev/null || echo 0)
    if [[ "$HAS_DIRECTOR" -eq 0 ]]; then
        echo "Applying migration 006-director-role..."
        sqlite3 "$DB" "
BEGIN EXCLUSIVE;
CREATE TABLE agents_v2 (
    identity        TEXT NOT NULL,
    user_id         TEXT NOT NULL DEFAULT 'default',
    role            TEXT NOT NULL CHECK (role IN ('director','supervisor','worker','approver','critic','merger')),
    project         TEXT,
    status          TEXT NOT NULL DEFAULT 'idle' CHECK (status IN ('idle','active','blocked')),
    arch            TEXT NOT NULL DEFAULT '',
    host            TEXT NOT NULL DEFAULT '',
    parent_identity TEXT,
    created_at      TEXT NOT NULL DEFAULT (datetime('now')),
    updated_at      TEXT NOT NULL DEFAULT (datetime('now')),
    PRIMARY KEY (identity, user_id)
);
INSERT OR IGNORE INTO agents_v2 (identity, user_id, role, project, status, arch, host, created_at, updated_at)
    SELECT identity, user_id, role, project, status, arch, host, created_at, updated_at FROM agents;
DROP TABLE agents;
ALTER TABLE agents_v2 RENAME TO agents;
INSERT OR IGNORE INTO schema_migrations (version) VALUES ('006-director-role');
COMMIT;
"
        echo "Migration 006 applied."
    else
        echo "Migration 006 already applied."
    fi
    # ── Migration 007: heartbeat_at column for director liveness ───────────────
    HAS_HEARTBEAT=$(sqlite3 "$DB" "SELECT COUNT(*) FROM pragma_table_info('agents') WHERE name='heartbeat_at';")
    if [[ "$HAS_HEARTBEAT" -eq 0 ]]; then
        echo "Applying migration 007-heartbeat..."
        sqlite3 "$DB" "ALTER TABLE agents ADD COLUMN heartbeat_at TEXT;"
        sqlite3 "$DB" "INSERT OR IGNORE INTO schema_migrations (version) VALUES ('007-heartbeat');"
        echo "Migration 007 applied."
    else
        echo "Migration 007 already applied."
    fi
    # ── Migration 008: slack_notifications table ────────────────────────────────
    SLACK_TABLE=$(sqlite3 "$DB" "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='slack_notifications';")
    if [[ "$SLACK_TABLE" -eq 0 ]]; then
        echo "Applying migration 008-slack-notifications..."
        sqlite3 "$DB" < "$SCRIPT_DIR/../db/migrations/008-slack-notifications.sql"
        echo "Migration 008 applied."
    else
        echo "Migration 008 already applied."
    fi
    # ── Migration 013: WAL mode ────────────────────────────────────────────────
    WAL_MIGRATED=$(sqlite3 "$DB" "SELECT COUNT(*) FROM schema_migrations WHERE version='013-wal-mode';" 2>/dev/null || echo 0)
    if [[ "$WAL_MIGRATED" -eq 0 ]]; then
        echo "Applying migration 013-wal-mode..."
        sqlite3 "$DB" < "$SCRIPT_DIR/../db/migrations/013-wal-mode.sql"
        echo "Migration 013 applied."
    else
        echo "Migration 013 already applied."
    fi
    exit 0
fi

echo "Creating database from schema..."
sqlite3 "$DB_PATH" < "$SCHEMA_PATH"
# Enforce WAL mode (schema.sql sets it, but verify)
sqlite3 "$DB_PATH" "PRAGMA journal_mode=WAL; PRAGMA busy_timeout=5000;"
echo "Database initialized at $DB_PATH"

# Verify
COUNT=$(sqlite3 "$DB_PATH" "SELECT COUNT(*) FROM agents;")
echo "Seeded $COUNT agents."
