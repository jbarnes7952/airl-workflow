-- 010_overseer_parent.sql
--
-- Allow Directors to nest under Overseers via parent_identity, so the
-- agent hierarchy is represented in the database rather than inferred
-- by the dashboard.
--
-- The existing FK (fk_agents_parent, added in 002) still guarantees the
-- parent row exists. Role-pairing enforcement moves to the application
-- layer: register_with_overseer is the only writer that sets a
-- director's parent_identity, and it only writes overseer identities.
--
-- The relaxed CHECK below is a light guardrail that matches the
-- established identity convention (overseer:<user>:<instance>) and
-- prevents a director from being reparented to a non-overseer role.

ALTER TABLE agents DROP CONSTRAINT IF EXISTS agents_director_shape;

ALTER TABLE agents ADD CONSTRAINT agents_director_shape
    CHECK (role != 'director'
           OR parent_identity IS NULL
           OR parent_identity LIKE 'overseer:%');
