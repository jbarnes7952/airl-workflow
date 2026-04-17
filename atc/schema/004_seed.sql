-- ATC v2 seed rows. Applied after 001..003.
--
-- Note: the v1 singleton agent rows (supervisor:workflow:01, etc.) are
-- intentionally NOT seeded. Under v2 hard registration, Supervisors are
-- per-project with a Director parent; a parentless 'supervisor' row
-- with null project would fail the agents_supervisor_shape CHECK.

BEGIN;

-- Project versions: initial per-project semver entries.
INSERT INTO project_versions (project) VALUES
    ('AIRL'),
    ('CairLI'),
    ('airline'),
    ('AIRL_castle'),
    ('airl_kafka_cli'),
    ('AirTraffic')
ON CONFLICT DO NOTHING;

-- ID sequences: atomic counters for generated artifact IDs.
-- 'TE' added by v1 migration 011-test-enforcement; included here so a
-- fresh v2 DB has the full set from day one.
INSERT INTO id_sequences (sequence_name, user_id) VALUES
    ('SUB',     'default'),
    ('ESC',     'default'),
    ('REQ',     'default'),
    ('APPROVE', 'default'),
    ('SPEC',    'default'),
    ('TE',      'default')
ON CONFLICT DO NOTHING;

INSERT INTO schema_migrations (version) VALUES ('atc-004-seed')
ON CONFLICT DO NOTHING;

COMMIT;
