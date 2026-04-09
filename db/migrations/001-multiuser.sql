PRAGMA foreign_keys=OFF;
BEGIN;

-- Add user_id column to all state tables (additive; existing rows get 'default')
ALTER TABLE agents         ADD COLUMN user_id TEXT NOT NULL DEFAULT 'default';
ALTER TABLE issue_queue    ADD COLUMN user_id TEXT NOT NULL DEFAULT 'default';
ALTER TABLE worktrees      ADD COLUMN user_id TEXT NOT NULL DEFAULT 'default';
ALTER TABLE approval_specs ADD COLUMN user_id TEXT NOT NULL DEFAULT 'default';
ALTER TABLE escalations    ADD COLUMN user_id TEXT NOT NULL DEFAULT 'default';
ALTER TABLE req_specs      ADD COLUMN user_id TEXT NOT NULL DEFAULT 'default';

-- Relax UNIQUE on issue_queue.issue_ref — allow same ref per user
CREATE TABLE issue_queue_new (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    project     TEXT NOT NULL,
    issue_ref   TEXT NOT NULL,
    user_id     TEXT NOT NULL DEFAULT 'default',
    title       TEXT NOT NULL,
    priority    INTEGER NOT NULL DEFAULT 50,
    status      TEXT NOT NULL DEFAULT 'queued'
        CHECK (status IN ('queued','assigned','completed','cancelled')),
    assigned_to TEXT,
    created_at  TEXT NOT NULL DEFAULT (datetime('now')),
    updated_at  TEXT NOT NULL DEFAULT (datetime('now')),
    UNIQUE (issue_ref, user_id)
);
INSERT INTO issue_queue_new
    SELECT id, project, issue_ref, 'default', title, priority, status,
           assigned_to, created_at, updated_at
    FROM issue_queue;
DROP TABLE issue_queue;
ALTER TABLE issue_queue_new RENAME TO issue_queue;

-- Replace worktrees PRIMARY KEY with composite (name, user_id)
CREATE TABLE worktrees_new (
    name        TEXT NOT NULL,
    user_id     TEXT NOT NULL DEFAULT 'default',
    repo        TEXT NOT NULL,
    issue_ref   TEXT NOT NULL,
    worker_id   TEXT NOT NULL,
    status      TEXT NOT NULL DEFAULT 'active'
        CHECK (status IN ('active','submitted','merged','abandoned')),
    created_at  TEXT NOT NULL DEFAULT (datetime('now')),
    updated_at  TEXT NOT NULL DEFAULT (datetime('now')),
    PRIMARY KEY (name, user_id)
);
INSERT INTO worktrees_new
    SELECT name, 'default', repo, issue_ref, worker_id, status, created_at, updated_at
    FROM worktrees;
DROP TABLE worktrees;
ALTER TABLE worktrees_new RENAME TO worktrees;

-- DB sequences: replace file-based ID generation
CREATE TABLE id_sequences (
    sequence_name TEXT NOT NULL,
    user_id       TEXT NOT NULL DEFAULT 'default',
    next_value    INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (sequence_name, user_id)
);
INSERT INTO id_sequences (sequence_name, user_id) VALUES
    ('SUB',     'default'),
    ('ESC',     'default'),
    ('REQ',     'default'),
    ('APPROVE', 'default'),
    ('SPEC',    'default');

COMMIT;
PRAGMA foreign_keys=ON;
