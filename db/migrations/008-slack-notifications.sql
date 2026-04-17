PRAGMA journal_mode=DELETE;

CREATE TABLE IF NOT EXISTS slack_notifications (
    id           INTEGER PRIMARY KEY AUTOINCREMENT,
    event_type   TEXT NOT NULL,
    entity_id    TEXT NOT NULL,
    slack_ts     TEXT,
    slack_channel TEXT NOT NULL,
    sent_at      TEXT NOT NULL DEFAULT (datetime('now')),
    UNIQUE(event_type, entity_id)
);

INSERT OR IGNORE INTO schema_migrations (version) VALUES ('008-slack-notifications');
