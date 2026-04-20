-- ATC v2 initial schema — flattened 1:1 port of airl-workflow v1 SQLite
-- schema (db/schema.sql + db/migrations/001..013) into Postgres.
--
-- Fidelity decisions (per user, 2026-04-16):
--   • TEXT timestamps in 'YYYY-MM-DD HH:MM:SS' UTC (matches SQLite datetime('now'))
--   • INTEGER booleans (0/1), not BOOLEAN
--   • Mechanical substitutions only: AUTOINCREMENT → BIGSERIAL,
--     INSERT OR IGNORE → ON CONFLICT DO NOTHING,
--     datetime('now') → datetime_now() helper.
-- Tree-enforcement constraints (FK + CHECK + partial-unique) live in
-- 002_hard_registration.sql. Forge columns live in 003_forge_fields.sql.
-- Seed rows live in 004_seed.sql.

BEGIN;

-- Helper: UTC timestamp as text with explicit +00 offset so ::timestamptz
-- casts always resolve as UTC regardless of the server's local timezone.
CREATE OR REPLACE FUNCTION datetime_now() RETURNS text AS $$
    SELECT to_char(now() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS') || '+00';
$$ LANGUAGE sql STABLE;


-- ──────────────────────────── agents ────────────────────────────
-- Final shape after migrations 010-researcher-role + 011-test-enforcement.
CREATE TABLE IF NOT EXISTS agents (
    identity        TEXT NOT NULL,
    user_id         TEXT NOT NULL DEFAULT 'default',
    role            TEXT NOT NULL CHECK (role IN (
                        'director','supervisor','worker','approver',
                        'critic','merger','researcher','test-enforcer')),
    project         TEXT,
    status          TEXT NOT NULL DEFAULT 'idle'
                        CHECK (status IN ('idle','active','blocked')),
    arch            TEXT NOT NULL DEFAULT '',
    host            TEXT NOT NULL DEFAULT '',
    parent_identity TEXT,
    heartbeat_at    TEXT,
    created_at      TEXT NOT NULL DEFAULT datetime_now(),
    updated_at      TEXT NOT NULL DEFAULT datetime_now(),
    PRIMARY KEY (identity, user_id)
);


-- ──────────────────────── schema_migrations ────────────────────────
CREATE TABLE IF NOT EXISTS schema_migrations (
    version    TEXT PRIMARY KEY,
    applied_at TEXT NOT NULL DEFAULT datetime_now()
);


-- ──────────────────────────── issue_queue ────────────────────────────
-- Final shape after 001 + 002 + 003 + 004 + 010.
CREATE TABLE IF NOT EXISTS issue_queue (
    id              BIGSERIAL PRIMARY KEY,
    project         TEXT NOT NULL,
    issue_ref       TEXT NOT NULL,
    creator_id      TEXT NOT NULL DEFAULT 'default',
    worker_user_id  TEXT,
    title           TEXT NOT NULL,
    priority        INTEGER NOT NULL DEFAULT 50,
    status          TEXT NOT NULL DEFAULT 'queued'
                        CHECK (status IN ('queued','assigned','completed','cancelled')),
    assigned_to     TEXT,
    arch_constraint TEXT,
    job_type        TEXT NOT NULL DEFAULT 'implement',
    blocked_by      TEXT,
    created_at      TEXT NOT NULL DEFAULT datetime_now(),
    updated_at      TEXT NOT NULL DEFAULT datetime_now(),
    UNIQUE (issue_ref, creator_id)
);

-- Cross-creator dedup (from 010-issue-queue-dedup).
CREATE UNIQUE INDEX IF NOT EXISTS uq_issue_queue
    ON issue_queue (issue_ref, project);


-- ──────────────────────────── worktrees ────────────────────────────
CREATE TABLE IF NOT EXISTS worktrees (
    name        TEXT NOT NULL,
    user_id     TEXT NOT NULL DEFAULT 'default',
    repo        TEXT NOT NULL,
    issue_ref   TEXT NOT NULL,
    worker_id   TEXT NOT NULL,
    status      TEXT NOT NULL DEFAULT 'active'
                    CHECK (status IN ('active','submitted','merged','abandoned')),
    created_at  TEXT NOT NULL DEFAULT datetime_now(),
    updated_at  TEXT NOT NULL DEFAULT datetime_now(),
    PRIMARY KEY (name, user_id)
);


-- ──────────────────────────── req_specs ────────────────────────────
CREATE TABLE IF NOT EXISTS req_specs (
    spec_id          TEXT PRIMARY KEY,
    requesting_agent TEXT NOT NULL,
    source_repo      TEXT NOT NULL,
    target_repo      TEXT NOT NULL,
    reason           TEXT NOT NULL,
    proposed_change  TEXT NOT NULL,
    priority         TEXT NOT NULL DEFAULT 'Normal'
                         CHECK (priority IN ('Blocking','High','Normal')),
    status           TEXT NOT NULL DEFAULT 'pending_review'
                         CHECK (status IN ('pending_review','approved','dispatched',
                                           'completed','rejected')),
    artifact_path    TEXT,
    user_id          TEXT NOT NULL DEFAULT 'default',
    created_at       TEXT NOT NULL DEFAULT datetime_now(),
    updated_at       TEXT NOT NULL DEFAULT datetime_now()
);


-- ──────────────────────────── blocked_workers ────────────────────────────
CREATE TABLE IF NOT EXISTS blocked_workers (
    worker_id   TEXT NOT NULL,
    req_spec_id TEXT NOT NULL REFERENCES req_specs(spec_id),
    resolved    INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (worker_id, req_spec_id)
);


-- ──────────────────────────── approval_specs ────────────────────────────
-- Final shape after 009-fixpoint-gate.
CREATE TABLE IF NOT EXISTS approval_specs (
    spec_id           TEXT PRIMARY KEY,
    project           TEXT NOT NULL,
    repo              TEXT NOT NULL,
    worker_id         TEXT NOT NULL,
    issue_ref         TEXT NOT NULL,
    worktree          TEXT NOT NULL,
    summary           TEXT NOT NULL,
    test_results      TEXT NOT NULL,
    g3_verified       INTEGER,
    critic_status     TEXT NOT NULL
                          CHECK (critic_status IN ('approved','approved_with_advisory')),
    merge_status      TEXT NOT NULL DEFAULT 'pending'
                          CHECK (merge_status IN ('pending','merged','failed')),
    artifact_path     TEXT,
    user_id           TEXT NOT NULL DEFAULT 'default',
    created_at        TEXT NOT NULL DEFAULT datetime_now(),
    fixpoint_verified INTEGER NOT NULL DEFAULT 0
);


-- ──────────────────────────── escalations ────────────────────────────
CREATE TABLE IF NOT EXISTS escalations (
    report_id          TEXT PRIMARY KEY,
    submission_type    TEXT NOT NULL CHECK (submission_type IN ('code_change','req_spec')),
    worker_id          TEXT NOT NULL,
    issue_ref          TEXT NOT NULL,
    reason             TEXT NOT NULL
                           CHECK (reason IN ('critic_block','extensive_rework',
                                             'cross_repo','rejection')),
    critic_category    TEXT,
    recommended_action TEXT
                           CHECK (recommended_action IN ('re_scope','cancel',
                                                         're_assign','user_decision')),
    resolution_status  TEXT NOT NULL DEFAULT 'open'
                           CHECK (resolution_status IN ('open','resolved','cancelled')),
    artifact_path      TEXT,
    user_id            TEXT NOT NULL DEFAULT 'default',
    created_at         TEXT NOT NULL DEFAULT datetime_now(),
    resolved_at        TEXT
);


-- ──────────────────────────── compiler_checks ────────────────────────────
CREATE TABLE IF NOT EXISTS compiler_checks (
    id          BIGSERIAL PRIMARY KEY,
    worker_id   TEXT NOT NULL,
    project     TEXT NOT NULL,
    verified    INTEGER NOT NULL,
    checked_at  TEXT NOT NULL DEFAULT datetime_now()
);


-- ──────────────────────────── audit_log ────────────────────────────
CREATE TABLE IF NOT EXISTS audit_log (
    id          BIGSERIAL PRIMARY KEY,
    actor       TEXT NOT NULL,
    action      TEXT NOT NULL,
    target      TEXT NOT NULL,
    detail      TEXT,
    logged_at   TEXT NOT NULL DEFAULT datetime_now()
);


-- ──────────────────────────── project_versions ────────────────────────────
CREATE TABLE IF NOT EXISTS project_versions (
    project     TEXT PRIMARY KEY,
    major       INTEGER NOT NULL DEFAULT 0,
    minor       INTEGER NOT NULL DEFAULT 1,
    patch       INTEGER NOT NULL DEFAULT 0,
    updated_by  TEXT,
    updated_at  TEXT NOT NULL DEFAULT datetime_now()
);


-- ──────────────────────────── version_history ────────────────────────────
CREATE TABLE IF NOT EXISTS version_history (
    id            BIGSERIAL PRIMARY KEY,
    project       TEXT NOT NULL,
    from_version  TEXT NOT NULL,
    to_version    TEXT NOT NULL,
    bump_type     TEXT NOT NULL CHECK (bump_type IN ('patch','minor','major')),
    approval_spec TEXT NOT NULL,
    issue_ref     TEXT NOT NULL,
    bumped_at     TEXT NOT NULL DEFAULT datetime_now()
);


-- ──────────────────────────── gh_issues ────────────────────────────
-- Final shape after 012-gh-processing-lock.
-- Table kept named gh_issues for v1 parity; forge discrimination lives in
-- 003_forge_fields.sql (adds `forge` column).
CREATE TABLE IF NOT EXISTS gh_issues (
    id                BIGSERIAL PRIMARY KEY,
    gh_issue_number   INTEGER NOT NULL,
    gh_repo           TEXT NOT NULL,
    gh_url            TEXT NOT NULL,
    title             TEXT NOT NULL,
    body              TEXT NOT NULL,
    image_desc        TEXT,
    workflow_stage    TEXT NOT NULL DEFAULT 'pending_triage'
                          CHECK (workflow_stage IN (
                              'pending_triage','rejected',
                              'plan_pending','plan_review',
                              'spec_pending','spec_review',
                              'dispatched','in_progress',
                              'completed','cancelled'
                          )),
    project           TEXT,
    priority          INTEGER DEFAULT 50,
    issue_ref         TEXT,
    plan_comment_id   TEXT,
    spec_comment_id   TEXT,
    creator_id        TEXT NOT NULL DEFAULT 'default',
    created_at        TEXT NOT NULL DEFAULT datetime_now(),
    updated_at        TEXT NOT NULL DEFAULT datetime_now(),
    processing_by     TEXT,
    processing_since  TEXT,
    UNIQUE (gh_issue_number, gh_repo)
);


-- ──────────────────────────── ci_failures ────────────────────────────
CREATE TABLE IF NOT EXISTS ci_failures (
    id             BIGSERIAL PRIMARY KEY,
    repo           TEXT NOT NULL,
    run_id         TEXT NOT NULL,
    head_sha       TEXT NOT NULL,
    workflow       TEXT NOT NULL,
    conclusion     TEXT NOT NULL,
    issue_ref      TEXT,
    log_path       TEXT,
    detected_at    TEXT NOT NULL DEFAULT datetime_now(),
    dispatched_at  TEXT,
    UNIQUE (repo, run_id)
);


-- ──────────────────────────── id_sequences ────────────────────────────
CREATE TABLE IF NOT EXISTS id_sequences (
    sequence_name TEXT NOT NULL,
    user_id       TEXT NOT NULL DEFAULT 'default',
    next_value    INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (sequence_name, user_id)
);


-- ──────────────────────────── slack_notifications ────────────────────────────
CREATE TABLE IF NOT EXISTS slack_notifications (
    id            BIGSERIAL PRIMARY KEY,
    event_type    TEXT NOT NULL,
    entity_id     TEXT NOT NULL,
    slack_ts      TEXT,
    slack_channel TEXT NOT NULL,
    sent_at       TEXT NOT NULL DEFAULT datetime_now(),
    UNIQUE (event_type, entity_id)
);


-- ──────────────────────────── fixpoint_checks ────────────────────────────
CREATE TABLE IF NOT EXISTS fixpoint_checks (
    id           BIGSERIAL PRIMARY KEY,
    project      TEXT NOT NULL,
    issue_ref    TEXT NOT NULL,
    g3_build     TEXT NOT NULL,
    stage3_pass  INTEGER NOT NULL CHECK (stage3_pass IN (0, 1)),
    output       TEXT,
    checked_by   TEXT NOT NULL,
    checked_at   TEXT NOT NULL DEFAULT datetime_now()
);

CREATE INDEX IF NOT EXISTS idx_fixpoint_checks_issue
    ON fixpoint_checks (project, issue_ref, stage3_pass);


-- ──────────────────────────── test_enforcement ────────────────────────────
CREATE TABLE IF NOT EXISTS test_enforcement (
    id            BIGSERIAL PRIMARY KEY,
    worker_id     TEXT NOT NULL,
    issue_ref     TEXT NOT NULL,
    te_identity   TEXT NOT NULL,
    status        TEXT NOT NULL DEFAULT 'pending'
                      CHECK (status IN ('pending','passed','sent-back')),
    round         INTEGER NOT NULL DEFAULT 1,
    tests_written TEXT,
    failures      TEXT,
    artifact_path TEXT,
    user_id       TEXT NOT NULL DEFAULT 'default',
    created_at    TEXT NOT NULL DEFAULT datetime_now(),
    updated_at    TEXT NOT NULL DEFAULT datetime_now(),
    UNIQUE (worker_id, issue_ref, user_id)
);

CREATE INDEX IF NOT EXISTS idx_te_status
    ON test_enforcement (worker_id, issue_ref, status, user_id);


-- Record the v1 migrations this snapshot represents. Matches the strings
-- v1 inserts as it applies each migration, so migrate-from-sqlite.py
-- sees the same set already present and skips redundant work.
INSERT INTO schema_migrations (version) VALUES
    ('001-multiuser'),
    ('002-multihost'),
    ('003-verify-jobs'),
    ('004-creator-worker-split'),
    ('008-slack-notifications'),
    ('009-fixpoint-gate'),
    ('010-issue-queue-dedup'),
    ('010-researcher-role'),
    ('011-test-enforcement'),
    ('012-gh-processing-lock'),
    ('013-wal-mode'),
    ('atc-001-initial')
ON CONFLICT DO NOTHING;

COMMIT;
