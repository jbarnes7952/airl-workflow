-- 004-creator-worker-split.sql
-- Split issue_queue user_id into creator_id (who dispatched) and worker_user_id (who picks it up).
-- Previously user_id served both roles, causing cross-user queue invisibility.
PRAGMA journal_mode=DELETE;

CREATE TABLE IF NOT EXISTS schema_migrations (
    version TEXT PRIMARY KEY,
    applied_at TEXT NOT NULL DEFAULT (datetime('now'))
);

INSERT OR IGNORE INTO schema_migrations (version) VALUES ('004-creator-worker-split');

-- Rename user_id to creator_id
ALTER TABLE issue_queue RENAME COLUMN user_id TO creator_id;

-- Add worker_user_id: NULL until picked up, then set to the worker's AIRL_USER
ALTER TABLE issue_queue ADD COLUMN worker_user_id TEXT;
