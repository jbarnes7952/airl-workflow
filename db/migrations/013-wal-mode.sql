-- Migration 013: Switch to WAL journal mode for concurrent read/write support
PRAGMA journal_mode=WAL;
INSERT OR IGNORE INTO schema_migrations (version) VALUES ('013-wal-mode');
