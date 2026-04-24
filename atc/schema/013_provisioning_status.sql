-- ATC lifecycle rework — add 'provisioning' status for two-stage agent registration.
-- Enables parent-reserves-slot / agent-self-activates handshake.
--
-- Changes:
--   1. Extend agents.status CHECK to include 'provisioning'.
--   2. Rebuild uq_active_supervisor_per_project to block both 'active' and
--      'provisioning' rows for the same project, so the slot is reserved
--      atomically at pre-spawn time.
--
-- 'silent' and 'silent_parent' remain in the CHECK for back-compat with
-- existing rows; they will no longer be written. A future cleanup migration
-- can drop them.

BEGIN;

ALTER TABLE agents DROP CONSTRAINT IF EXISTS agents_status_check;
ALTER TABLE agents ADD CONSTRAINT agents_status_check
    CHECK (status IN ('idle','active','blocked','silent','silent_parent','provisioning'));

DROP INDEX IF EXISTS uq_active_supervisor_per_project;
CREATE UNIQUE INDEX uq_active_supervisor_per_project
    ON agents (project)
    WHERE role = 'supervisor' AND status IN ('active','provisioning');

INSERT INTO schema_migrations (version) VALUES ('atc-013-provisioning-status')
ON CONFLICT DO NOTHING;

COMMIT;
