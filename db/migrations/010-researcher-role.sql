-- Migration 010: Add 'researcher' to agents.role CHECK constraint
-- SQLite cannot ALTER a CHECK constraint directly — recreate the table.

PRAGMA foreign_keys=OFF;

CREATE TABLE agents_new (
    identity        TEXT NOT NULL,
    user_id         TEXT NOT NULL DEFAULT 'default',
    role            TEXT NOT NULL CHECK (role IN ('director','supervisor','worker','approver','critic','merger','researcher')),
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

INSERT OR IGNORE INTO schema_migrations (version) VALUES ('010-researcher-role');
