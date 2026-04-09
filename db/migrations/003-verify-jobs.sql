-- 003-verify-jobs.sql: add job_type and blocked_by to issue_queue
PRAGMA journal_mode=DELETE;

CREATE TABLE IF NOT EXISTS schema_migrations (
    version TEXT PRIMARY KEY,
    applied_at TEXT NOT NULL DEFAULT (datetime('now'))
);

INSERT OR IGNORE INTO schema_migrations (version) VALUES ('003-verify-jobs');

ALTER TABLE issue_queue ADD COLUMN job_type TEXT NOT NULL DEFAULT 'implement';
ALTER TABLE issue_queue ADD COLUMN blocked_by TEXT;
