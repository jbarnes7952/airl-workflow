-- ATC v2 Phase 2 — capability advertisement + heartbeat-based silence detection.
-- Applies on top of 001..004.

BEGIN;

-- Capabilities JSONB column for Director registrations (checkouts,
-- build_tools, claude_account, max_supervisors, user). Other roles may
-- populate it too later.
ALTER TABLE agents ADD COLUMN IF NOT EXISTS capabilities JSONB;

-- Extend status CHECK to include heartbeat states.
--   'silent'         — this agent's own heartbeat timed out
--   'silent_parent'  — an ancestor went silent (cascaded)
-- Dropping the unnamed original CHECK by its auto-generated name; then
-- re-adding the extended form. Superset of prior allowed values, so
-- existing rows remain valid.
ALTER TABLE agents DROP CONSTRAINT IF EXISTS agents_status_check;
ALTER TABLE agents ADD CONSTRAINT agents_status_check
    CHECK (status IN ('idle','active','blocked','silent','silent_parent'));

INSERT INTO schema_migrations (version) VALUES ('atc-005-phase2')
ON CONFLICT DO NOTHING;

COMMIT;
