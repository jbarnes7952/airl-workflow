-- ATC v2 — ephemeral per-spawn bearer tokens for Director-minted Supervisors
-- and Supervisor-minted Workers/Critics/etc.
--
-- Added to support the "mint_child_token" MCP tool. The static tokens.json
-- map still wins on collision; this table is the fallback lookup path for
-- runtime-minted, short-lived credentials.

BEGIN;

CREATE TABLE IF NOT EXISTS ephemeral_tokens (
    token            TEXT PRIMARY KEY,
    identity         TEXT NOT NULL,
    role             TEXT NOT NULL CHECK (role IN (
                        'supervisor','worker','critic','researcher','test-enforcer')),
    parent_identity  TEXT NOT NULL,
    expires_at       TEXT NOT NULL,
    revoked_at       TEXT,
    last_used_at     TEXT,
    created_at       TEXT NOT NULL DEFAULT datetime_now()
);

CREATE INDEX IF NOT EXISTS idx_ephemeral_identity
    ON ephemeral_tokens(identity) WHERE revoked_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_ephemeral_parent
    ON ephemeral_tokens(parent_identity);
CREATE INDEX IF NOT EXISTS idx_ephemeral_expires
    ON ephemeral_tokens(expires_at) WHERE revoked_at IS NULL;

INSERT INTO schema_migrations (version) VALUES ('009_ephemeral_tokens')
    ON CONFLICT DO NOTHING;

COMMIT;
