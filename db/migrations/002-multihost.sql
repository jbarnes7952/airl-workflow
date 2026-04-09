PRAGMA foreign_keys=OFF;
BEGIN;

CREATE TABLE IF NOT EXISTS schema_migrations (
    version    TEXT PRIMARY KEY,
    applied_at TEXT NOT NULL DEFAULT (datetime('now'))
);
INSERT OR IGNORE INTO schema_migrations (version) VALUES ('001-multiuser');

ALTER TABLE agents ADD COLUMN arch TEXT NOT NULL DEFAULT '';
ALTER TABLE agents ADD COLUMN host TEXT NOT NULL DEFAULT '';
ALTER TABLE issue_queue ADD COLUMN arch_constraint TEXT;

COMMIT;
PRAGMA foreign_keys=ON;
PRAGMA journal_mode=DELETE;
INSERT OR IGNORE INTO schema_migrations (version) VALUES ('002-multihost');
