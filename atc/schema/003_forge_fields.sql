-- ATC v2 forge-agnostic fields.
-- Preserves v1 table names (gh_issues, ci_failures) for fidelity; adds
-- a `forge` column to identify which forge each row originated from.
-- Default 'gitea-local' matches the post-migration primary forge.

BEGIN;

ALTER TABLE gh_issues
    ADD COLUMN IF NOT EXISTS forge TEXT NOT NULL DEFAULT 'gitea-local';

ALTER TABLE ci_failures
    ADD COLUMN IF NOT EXISTS forge TEXT NOT NULL DEFAULT 'gitea-local';

CREATE INDEX IF NOT EXISTS idx_gh_issues_forge_repo
    ON gh_issues (forge, gh_repo);

CREATE INDEX IF NOT EXISTS idx_ci_failures_forge_repo
    ON ci_failures (forge, repo);

INSERT INTO schema_migrations (version) VALUES ('atc-003-forge-fields')
ON CONFLICT DO NOTHING;

COMMIT;
