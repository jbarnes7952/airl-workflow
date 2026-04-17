-- ATC v2 hard registration — enforces the agent tree at the DB layer.
-- Applies on top of 001_initial.sql.
--
-- Invariants enforced here:
--   • Every non-Director agent has an existing parent_identity (FK).
--   • Role-specific required fields (project, issue_ref, chunk_id) are
--     non-null for the roles that need them (CHECK).
--   • One active Supervisor per project (partial unique index).
--   • One active Worker per (issue_ref, chunk_id) (partial unique index).

BEGIN;

-- New columns for Worker chunk-keyed binding.
ALTER TABLE agents ADD COLUMN IF NOT EXISTS issue_ref TEXT;
ALTER TABLE agents ADD COLUMN IF NOT EXISTS chunk_id  TEXT;

-- v1's PK is the composite (identity, user_id), but v2 treats identity
-- as globally unique (the role:project:user:instance format already
-- encodes the user). The self-referencing parent FK needs a unique
-- target, so add a standalone unique index on identity. This also
-- enforces the v2 invariant: no two active agents share an identity.
CREATE UNIQUE INDEX IF NOT EXISTS uq_agents_identity
    ON agents (identity);

-- Self-referencing FK: parent_identity, if set, must reference an
-- existing agent identity. Orphans can never be silently created —
-- parent must be unregistered (or reassigned) deliberately.
ALTER TABLE agents
    ADD CONSTRAINT fk_agents_parent
    FOREIGN KEY (parent_identity) REFERENCES agents(identity)
    DEFERRABLE INITIALLY IMMEDIATE;

-- Role-shape CHECKs.
ALTER TABLE agents ADD CONSTRAINT agents_director_shape
    CHECK (role != 'director' OR parent_identity IS NULL);

ALTER TABLE agents ADD CONSTRAINT agents_supervisor_shape
    CHECK (role != 'supervisor' OR
           (project IS NOT NULL AND parent_identity IS NOT NULL));

ALTER TABLE agents ADD CONSTRAINT agents_worker_shape
    CHECK (role != 'worker' OR
           (project IS NOT NULL AND issue_ref IS NOT NULL
            AND chunk_id IS NOT NULL AND parent_identity IS NOT NULL));

-- One active Supervisor per project, globally.
CREATE UNIQUE INDEX IF NOT EXISTS uq_active_supervisor_per_project
    ON agents (project)
    WHERE role = 'supervisor' AND status = 'active';

-- One active Worker per (issue_ref, chunk_id), globally.
CREATE UNIQUE INDEX IF NOT EXISTS uq_active_worker_per_chunk
    ON agents (issue_ref, chunk_id)
    WHERE role = 'worker' AND status = 'active';

INSERT INTO schema_migrations (version) VALUES ('atc-002-hard-registration')
ON CONFLICT DO NOTHING;

COMMIT;
