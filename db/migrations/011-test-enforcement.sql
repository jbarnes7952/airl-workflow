-- Migration 011: Add 'test-enforcer' role + test_enforcement tracking table
-- Recreates agents table to extend the role CHECK constraint.

PRAGMA foreign_keys=OFF;

CREATE TABLE agents_new (
    identity        TEXT NOT NULL,
    user_id         TEXT NOT NULL DEFAULT 'default',
    role            TEXT NOT NULL CHECK (role IN ('director','supervisor','worker','approver','critic','merger','researcher','test-enforcer')),
    project         TEXT,
    status          TEXT NOT NULL DEFAULT 'idle' CHECK (status IN ('idle','active','blocked')),
    arch            TEXT NOT NULL DEFAULT '',
    host            TEXT NOT NULL DEFAULT '',
    parent_identity TEXT,
    heartbeat_at    TEXT,
    created_at      TEXT NOT NULL DEFAULT (datetime('now')),
    updated_at      TEXT NOT NULL DEFAULT (datetime('now')),
    PRIMARY KEY (identity, user_id)
);

INSERT INTO agents_new SELECT * FROM agents;
DROP TABLE agents;
ALTER TABLE agents_new RENAME TO agents;

PRAGMA foreign_keys=ON;

-- Track TE status per Worker+issue (one row, updated in-place each round)
CREATE TABLE IF NOT EXISTS test_enforcement (
    id            INTEGER PRIMARY KEY AUTOINCREMENT,
    worker_id     TEXT NOT NULL,
    issue_ref     TEXT NOT NULL,
    te_identity   TEXT NOT NULL,
    status        TEXT NOT NULL DEFAULT 'pending'
        CHECK (status IN ('pending', 'passed', 'sent-back')),
    round         INTEGER NOT NULL DEFAULT 1,   -- increments each TE cycle
    tests_written TEXT,   -- description of tests TE wrote/ran
    failures      TEXT,   -- failure details when sent-back
    artifact_path TEXT,
    user_id       TEXT NOT NULL DEFAULT 'default',
    created_at    TEXT NOT NULL DEFAULT (datetime('now')),
    updated_at    TEXT NOT NULL DEFAULT (datetime('now')),
    UNIQUE (worker_id, issue_ref, user_id)
);

CREATE INDEX IF NOT EXISTS idx_te_status
    ON test_enforcement (worker_id, issue_ref, status, user_id);

INSERT OR IGNORE INTO id_sequences (sequence_name, user_id, next_value)
    SELECT 'TE', user_id, 0 FROM (SELECT DISTINCT user_id FROM agents) WHERE user_id != 'default';
INSERT OR IGNORE INTO id_sequences (sequence_name, user_id, next_value) VALUES ('TE', 'default', 0);

INSERT OR IGNORE INTO schema_migrations (version) VALUES ('011-test-enforcement');
