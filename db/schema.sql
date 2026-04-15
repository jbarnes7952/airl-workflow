-- AIRL Multi-Agent Workflow Schema
-- Source: airl_multiagent_spec_v0.4 §6

PRAGMA journal_mode=WAL;
PRAGMA busy_timeout=5000;
PRAGMA foreign_keys=ON;

-- Agent identities: role:project:user:instance
CREATE TABLE IF NOT EXISTS agents (
    identity        TEXT NOT NULL,
    user_id         TEXT NOT NULL DEFAULT 'default',
    role            TEXT NOT NULL CHECK (role IN ('director','supervisor','worker','approver','critic','merger')),
    project         TEXT,
    status          TEXT NOT NULL DEFAULT 'idle' CHECK (status IN ('idle','active','blocked')),
    arch            TEXT NOT NULL DEFAULT '',
    host            TEXT NOT NULL DEFAULT '',
    parent_identity TEXT,                          -- supervisor's director, worker's supervisor
    heartbeat_at    TEXT,                          -- updated every ~30s by active director sessions
    created_at      TEXT NOT NULL DEFAULT (datetime('now')),
    updated_at      TEXT NOT NULL DEFAULT (datetime('now')),
    PRIMARY KEY (identity, user_id)
);

-- Schema migration tracking
CREATE TABLE IF NOT EXISTS schema_migrations (
    version    TEXT PRIMARY KEY,
    applied_at TEXT NOT NULL DEFAULT (datetime('now'))
);

-- Issue queue (§6: issue_queue)
CREATE TABLE IF NOT EXISTS issue_queue (
    id              INTEGER PRIMARY KEY AUTOINCREMENT,
    project         TEXT NOT NULL,
    issue_ref       TEXT NOT NULL,
    creator_id      TEXT NOT NULL DEFAULT 'default',  -- AIRL_USER who dispatched the issue
    worker_user_id  TEXT,                              -- AIRL_USER who picks it up (NULL until assigned)
    title           TEXT NOT NULL,
    priority        INTEGER NOT NULL DEFAULT 50,
    status          TEXT NOT NULL DEFAULT 'queued'
        CHECK (status IN ('queued','assigned','completed','cancelled')),
    assigned_to     TEXT,                              -- full worker agent identity string
    arch_constraint TEXT,
    job_type        TEXT NOT NULL DEFAULT 'implement',
    blocked_by      TEXT,
    created_at      TEXT NOT NULL DEFAULT (datetime('now')),
    updated_at      TEXT NOT NULL DEFAULT (datetime('now')),
    UNIQUE (issue_ref, project)
);

-- Worktree tracking (§6: worktrees)
CREATE TABLE IF NOT EXISTS worktrees (
    name        TEXT NOT NULL,
    user_id     TEXT NOT NULL DEFAULT 'default',
    repo        TEXT NOT NULL,
    issue_ref   TEXT NOT NULL,
    worker_id   TEXT NOT NULL,
    status      TEXT NOT NULL DEFAULT 'active'
        CHECK (status IN ('active','submitted','merged','abandoned')),
    created_at  TEXT NOT NULL DEFAULT (datetime('now')),
    updated_at  TEXT NOT NULL DEFAULT (datetime('now')),
    PRIMARY KEY (name, user_id)
);

-- Requirement Specs (§6: pending_req_specs)
CREATE TABLE IF NOT EXISTS req_specs (
    spec_id     TEXT PRIMARY KEY,
    requesting_agent TEXT NOT NULL,
    source_repo TEXT NOT NULL,
    target_repo TEXT NOT NULL,
    reason      TEXT NOT NULL,
    proposed_change TEXT NOT NULL,
    priority    TEXT NOT NULL DEFAULT 'Normal'
        CHECK (priority IN ('Blocking','High','Normal')),
    status      TEXT NOT NULL DEFAULT 'pending_review'
        CHECK (status IN ('pending_review','approved','dispatched','completed','rejected')),
    artifact_path TEXT,
    user_id     TEXT NOT NULL DEFAULT 'default',
    created_at  TEXT NOT NULL DEFAULT (datetime('now')),
    updated_at  TEXT NOT NULL DEFAULT (datetime('now'))
);

-- Blocked workers (§6: blocked_workers)
CREATE TABLE IF NOT EXISTS blocked_workers (
    worker_id   TEXT NOT NULL,
    req_spec_id TEXT NOT NULL REFERENCES req_specs(spec_id),
    resolved    INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (worker_id, req_spec_id)
);

-- Approval Specs (§6: approval_specs)
CREATE TABLE IF NOT EXISTS approval_specs (
    spec_id     TEXT PRIMARY KEY,
    project     TEXT NOT NULL,
    repo        TEXT NOT NULL,
    worker_id   TEXT NOT NULL,
    issue_ref   TEXT NOT NULL,
    worktree    TEXT NOT NULL,
    summary     TEXT NOT NULL,
    test_results TEXT NOT NULL,
    g3_verified INTEGER,
    critic_status TEXT NOT NULL
        CHECK (critic_status IN ('approved','approved_with_advisory')),
    merge_status TEXT NOT NULL DEFAULT 'pending'
        CHECK (merge_status IN ('pending','merged','failed')),
    artifact_path TEXT,
    user_id     TEXT NOT NULL DEFAULT 'default',
    created_at  TEXT NOT NULL DEFAULT (datetime('now'))
);

-- Escalation log (§6: escalations)
CREATE TABLE IF NOT EXISTS escalations (
    report_id   TEXT PRIMARY KEY,
    submission_type TEXT NOT NULL CHECK (submission_type IN ('code_change','req_spec')),
    worker_id   TEXT NOT NULL,
    issue_ref   TEXT NOT NULL,
    reason      TEXT NOT NULL
        CHECK (reason IN ('critic_block','extensive_rework','cross_repo','rejection')),
    critic_category TEXT,
    recommended_action TEXT
        CHECK (recommended_action IN ('re_scope','cancel','re_assign','user_decision')),
    resolution_status TEXT NOT NULL DEFAULT 'open'
        CHECK (resolution_status IN ('open','resolved','cancelled')),
    artifact_path TEXT,
    user_id     TEXT NOT NULL DEFAULT 'default',
    created_at  TEXT NOT NULL DEFAULT (datetime('now')),
    resolved_at TEXT
);

-- Compiler compliance checks (§6: compiler_checks)
CREATE TABLE IF NOT EXISTS compiler_checks (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    worker_id   TEXT NOT NULL,
    project     TEXT NOT NULL,
    verified    INTEGER NOT NULL,
    checked_at  TEXT NOT NULL DEFAULT (datetime('now'))
);

-- Audit log — records all state transitions for traceability
CREATE TABLE IF NOT EXISTS audit_log (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    actor       TEXT NOT NULL,       -- agent identity or 'system'
    action      TEXT NOT NULL,       -- dispatch, submit, review, approve, merge, escalate, revert, etc.
    target      TEXT NOT NULL,       -- issue_ref, spec_id, worktree name, etc.
    detail      TEXT,                -- human-readable description
    logged_at   TEXT NOT NULL DEFAULT (datetime('now'))
);

-- Project version tracking (semver)
CREATE TABLE IF NOT EXISTS project_versions (
    project     TEXT PRIMARY KEY,
    major       INTEGER NOT NULL DEFAULT 0,
    minor       INTEGER NOT NULL DEFAULT 1,
    patch       INTEGER NOT NULL DEFAULT 0,
    updated_by  TEXT,                -- approval spec that triggered the bump
    updated_at  TEXT NOT NULL DEFAULT (datetime('now'))
);

-- Version history log
CREATE TABLE IF NOT EXISTS version_history (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    project     TEXT NOT NULL,
    from_version TEXT NOT NULL,       -- e.g. '0.1.0'
    to_version  TEXT NOT NULL,        -- e.g. '0.2.0'
    bump_type   TEXT NOT NULL CHECK (bump_type IN ('patch','minor','major')),
    approval_spec TEXT NOT NULL,
    issue_ref   TEXT NOT NULL,
    bumped_at   TEXT NOT NULL DEFAULT (datetime('now'))
);

-- GitHub issue intake pipeline
-- Issues flow: pending_triage → plan_review → spec_review → dispatched → completed
CREATE TABLE IF NOT EXISTS gh_issues (
    id              INTEGER PRIMARY KEY AUTOINCREMENT,
    gh_issue_number INTEGER NOT NULL,
    gh_repo         TEXT NOT NULL,
    gh_url          TEXT NOT NULL,
    title           TEXT NOT NULL,
    body            TEXT NOT NULL,
    image_desc      TEXT,             -- AI description of any attached images
    workflow_stage  TEXT NOT NULL DEFAULT 'pending_triage'
        CHECK (workflow_stage IN (
            'pending_triage', 'rejected',
            'plan_pending',   'plan_review',
            'spec_pending',   'spec_review',
            'dispatched',     'in_progress',
            'completed',      'cancelled'
        )),
    project         TEXT,             -- target project (set at triage)
    priority        INTEGER DEFAULT 50,
    issue_ref       TEXT,             -- links to issue_queue.issue_ref once dispatched
    plan_comment_id TEXT,             -- GH comment ID where plan was posted
    spec_comment_id TEXT,             -- GH comment ID where spec was posted
    creator_id      TEXT NOT NULL DEFAULT 'default',
    created_at      TEXT NOT NULL DEFAULT (datetime('now')),
    updated_at      TEXT NOT NULL DEFAULT (datetime('now')),
    UNIQUE (gh_issue_number, gh_repo)
);

-- GitHub CI failure tracking
CREATE TABLE IF NOT EXISTS ci_failures (
    id            INTEGER PRIMARY KEY AUTOINCREMENT,
    repo          TEXT NOT NULL,           -- GitHub slug, e.g. 'owner/AIRL'
    run_id        TEXT NOT NULL,           -- GitHub Actions run ID
    head_sha      TEXT NOT NULL,
    workflow      TEXT NOT NULL,           -- workflow name
    conclusion    TEXT NOT NULL,           -- 'failure' | 'timed_out' | 'cancelled'
    issue_ref     TEXT,                    -- dispatched issue ref (NULL until dispatched)
    log_path      TEXT,                    -- artifacts/ci-failures/<issue-ref>.log
    detected_at   TEXT NOT NULL DEFAULT (datetime('now')),
    dispatched_at TEXT,
    UNIQUE(repo, run_id)
);

-- DB sequences: replace file-based ID generation (eliminates race conditions)
CREATE TABLE IF NOT EXISTS id_sequences (
    sequence_name TEXT NOT NULL,
    user_id       TEXT NOT NULL DEFAULT 'default',
    next_value    INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (sequence_name, user_id)
);

-- Seed the non-project agents (global/shared roles, not per-user)
INSERT OR IGNORE INTO agents (identity, user_id, role, project) VALUES
    ('supervisor:workflow:01', 'default', 'supervisor', NULL),
    ('approver:workflow:01',   'default', 'approver',   NULL),
    ('critic:workflow:01',     'default', 'critic',     NULL),
    ('merger:workflow:01',     'default', 'merger',     NULL);

-- Seed initial project versions
INSERT OR IGNORE INTO project_versions (project) VALUES
    ('AIRL'), ('CairLI'), ('airline'), ('AIRL_castle'), ('airl_kafka_cli'), ('AirTraffic');
