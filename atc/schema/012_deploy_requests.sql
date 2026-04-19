-- 012_deploy_requests.sql
--
-- NAS-side deployer sidecar queue. Directors (and merge_approved) push
-- rows in; the single `atc-deployer` container claims one at a time,
-- runs `docker compose up -d --build <targets>`, and records outcome.
--
-- Status lifecycle: pending → running → completed | failed.
-- Timestamps use TEXT + datetime_now() to match the repo convention
-- established by 001_initial.sql.

BEGIN;

CREATE TABLE IF NOT EXISTS deploy_requests (
    id            BIGSERIAL PRIMARY KEY,
    targets       TEXT[]  NOT NULL,
    reason        TEXT    NOT NULL DEFAULT 'manual',
    status        TEXT    NOT NULL DEFAULT 'pending'
                      CHECK (status IN ('pending','running','completed','failed')),
    requested_by  TEXT    NOT NULL,
    claimed_by    TEXT,
    claimed_at    TEXT,
    completed_at  TEXT,
    exit_code     INTEGER,
    log_excerpt   TEXT,
    created_at    TEXT    NOT NULL DEFAULT datetime_now()
);

-- Hot-path index: the deployer poll query filters on status='pending'
-- and orders by id; the dashboard also surfaces status='running'. A
-- partial index keeps the index tiny — completed/failed rows are dead
-- weight for lookups.
CREATE INDEX IF NOT EXISTS idx_deploy_requests_status_id
    ON deploy_requests (status, id)
    WHERE status IN ('pending', 'running');

-- Allow 'deployer' as an agents.role value so deploy_claim / complete
-- callers can pass require_caller(role='deployer') and so register_deployer
-- (W2's scope) has a valid row to insert. This relaxation is additive —
-- all pre-existing roles stay accepted.
ALTER TABLE agents DROP CONSTRAINT IF EXISTS agents_role_check;
ALTER TABLE agents ADD CONSTRAINT agents_role_check
    CHECK (role IN ('director','supervisor','worker','approver','critic',
                    'merger','researcher','test-enforcer','overseer',
                    'deployer'));

INSERT INTO schema_migrations (version)
VALUES ('atc-012-deploy-requests')
ON CONFLICT DO NOTHING;

COMMIT;
