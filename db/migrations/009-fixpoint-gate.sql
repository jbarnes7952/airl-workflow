-- Migration 009: Fixpoint gate enforcement
-- Adds fixpoint_verified tracking to approval_specs and a dedicated fixpoint_checks log.
-- merge.sh will refuse AIRL merges unless fixpoint_verified = 1.

-- approval_specs: distinguish g3_verified (compiler smoke) from fixpoint_verified (full Stage 3)
ALTER TABLE approval_specs ADD COLUMN fixpoint_verified INTEGER NOT NULL DEFAULT 0;

-- Dedicated fixpoint check log — one row per build attempt, keyed to issue_ref
CREATE TABLE IF NOT EXISTS fixpoint_checks (
    id           INTEGER PRIMARY KEY AUTOINCREMENT,
    project      TEXT NOT NULL,
    issue_ref    TEXT NOT NULL,
    g3_build     TEXT NOT NULL,   -- path to the g3 binary that was tested
    stage3_pass  INTEGER NOT NULL CHECK (stage3_pass IN (0, 1)),
    output       TEXT,            -- captured stdout/stderr for debugging
    checked_by   TEXT NOT NULL,   -- agent identity that ran the check
    checked_at   TEXT NOT NULL DEFAULT (datetime('now'))
);

CREATE INDEX IF NOT EXISTS idx_fixpoint_checks_issue ON fixpoint_checks (project, issue_ref, stage3_pass);

INSERT OR IGNORE INTO schema_migrations (version) VALUES ('009-fixpoint-gate');
