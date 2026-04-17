-- ATC v2 Phase 5 — event signaling (long-poll).
-- Applies on top of 001..006.
--
-- Replaces the v1 `SendMessage` primitive. Senders call signal_event() to
-- enqueue a row here; receivers call wait_for_event() which long-polls the
-- same table. ack_event() transitions delivered → consumed so the caller
-- (and tests) can see end-of-handshake.

BEGIN;

CREATE TABLE IF NOT EXISTS agent_events (
    event_id      TEXT PRIMARY KEY,                         -- UUID v4
    from_identity TEXT NOT NULL REFERENCES agents(identity),
    to_identity   TEXT NOT NULL REFERENCES agents(identity),
    event_type    TEXT NOT NULL,
    payload       JSONB,
    status        TEXT NOT NULL DEFAULT 'pending'
                      CHECK (status IN ('pending','delivered','consumed')),
    created_at    TEXT NOT NULL DEFAULT datetime_now(),
    delivered_at  TEXT,
    consumed_at   TEXT
);

CREATE INDEX IF NOT EXISTS idx_agent_events_recipient
    ON agent_events (to_identity, status, created_at);

CREATE INDEX IF NOT EXISTS idx_agent_events_sender
    ON agent_events (from_identity, created_at);

INSERT INTO schema_migrations (version) VALUES ('atc-007-phase5-signals')
ON CONFLICT DO NOTHING;

COMMIT;
