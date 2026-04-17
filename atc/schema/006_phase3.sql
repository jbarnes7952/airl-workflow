-- ATC v2 Phase 3 — Overseer role + inbox + broadcasts.
-- Applies on top of 001..005.

BEGIN;

-- Add 'overseer' to the role CHECK.
ALTER TABLE agents DROP CONSTRAINT IF EXISTS agents_role_check;
ALTER TABLE agents ADD CONSTRAINT agents_role_check
    CHECK (role IN ('director','supervisor','worker','approver','critic',
                    'merger','researcher','test-enforcer','overseer'));


-- ──────────────────── overseer_inbox ────────────────────
-- Messages from Directors/Supervisors up to an Overseer.
CREATE TABLE IF NOT EXISTS overseer_inbox (
    message_id        TEXT PRIMARY KEY,
    from_identity     TEXT NOT NULL REFERENCES agents(identity),
    overseer_identity TEXT REFERENCES agents(identity),
    message_type      TEXT NOT NULL
                          CHECK (message_type IN ('escalation','question','status','fyi')),
    subject           TEXT NOT NULL,
    body              TEXT NOT NULL,
    context_refs      JSONB,
    status            TEXT NOT NULL DEFAULT 'pending'
                          CHECK (status IN ('pending','acknowledged','resolved','cancelled')),
    resolution        TEXT,
    resolved_by       TEXT,
    created_at        TEXT NOT NULL DEFAULT datetime_now(),
    acknowledged_at   TEXT,
    resolved_at       TEXT
);

CREATE INDEX IF NOT EXISTS idx_overseer_inbox_status
    ON overseer_inbox (status, created_at);
CREATE INDEX IF NOT EXISTS idx_overseer_inbox_from
    ON overseer_inbox (from_identity, status);


-- ──────────────────── broadcasts ────────────────────
-- Overseer → all agents (optionally filtered by target_role).
CREATE TABLE IF NOT EXISTS broadcasts (
    id            BIGSERIAL PRIMARY KEY,
    from_identity TEXT NOT NULL REFERENCES agents(identity),
    message_type  TEXT NOT NULL,     -- 'pause','resume','merge_freeze','shutdown','info', ...
    payload       JSONB,
    target_role   TEXT,              -- null = all; otherwise a specific role
    created_at    TEXT NOT NULL DEFAULT datetime_now()
);

CREATE INDEX IF NOT EXISTS idx_broadcasts_created ON broadcasts (id);


-- Per-agent cursor tracking which broadcast id each has consumed.
ALTER TABLE agents ADD COLUMN IF NOT EXISTS last_broadcast_seen BIGINT NOT NULL DEFAULT 0;


INSERT INTO schema_migrations (version) VALUES ('atc-006-phase3')
ON CONFLICT DO NOTHING;

COMMIT;
