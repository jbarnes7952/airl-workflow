-- AIRL Multi-Agent Workflow Schema
-- Source: airl_multiagent_spec_v0.4 §6

PRAGMA journal_mode=WAL;
PRAGMA foreign_keys=ON;

-- Agent identities: role:project:instance
CREATE TABLE IF NOT EXISTS agents (
    identity    TEXT PRIMARY KEY,
    role        TEXT NOT NULL CHECK (role IN ('supervisor','worker','approver','critic','merger')),
    project     TEXT,
    status      TEXT NOT NULL DEFAULT 'idle' CHECK (status IN ('idle','active','blocked')),
    created_at  TEXT NOT NULL DEFAULT (datetime('now')),
    updated_at  TEXT NOT NULL DEFAULT (datetime('now'))
);

-- Issue queue (§6: issue_queue)
CREATE TABLE IF NOT EXISTS issue_queue (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    project     TEXT NOT NULL,
    issue_ref   TEXT NOT NULL UNIQUE,
    title       TEXT NOT NULL,
    priority    INTEGER NOT NULL DEFAULT 50,
    status      TEXT NOT NULL DEFAULT 'queued'
        CHECK (status IN ('queued','assigned','completed','cancelled')),
    assigned_to TEXT REFERENCES agents(identity),
    created_at  TEXT NOT NULL DEFAULT (datetime('now')),
    updated_at  TEXT NOT NULL DEFAULT (datetime('now'))
);

-- Worktree tracking (§6: worktrees)
CREATE TABLE IF NOT EXISTS worktrees (
    name        TEXT PRIMARY KEY,
    repo        TEXT NOT NULL,
    issue_ref   TEXT NOT NULL REFERENCES issue_queue(issue_ref),
    worker_id   TEXT NOT NULL REFERENCES agents(identity),
    status      TEXT NOT NULL DEFAULT 'active'
        CHECK (status IN ('active','submitted','merged','abandoned')),
    created_at  TEXT NOT NULL DEFAULT (datetime('now')),
    updated_at  TEXT NOT NULL DEFAULT (datetime('now'))
);

-- Requirement Specs (§6: pending_req_specs)
CREATE TABLE IF NOT EXISTS req_specs (
    spec_id     TEXT PRIMARY KEY,
    requesting_agent TEXT NOT NULL REFERENCES agents(identity),
    source_repo TEXT NOT NULL,
    target_repo TEXT NOT NULL,
    reason      TEXT NOT NULL,
    proposed_change TEXT NOT NULL,
    priority    TEXT NOT NULL DEFAULT 'Normal'
        CHECK (priority IN ('Blocking','High','Normal')),
    status      TEXT NOT NULL DEFAULT 'pending_review'
        CHECK (status IN ('pending_review','approved','dispatched','completed','rejected')),
    artifact_path TEXT,
    created_at  TEXT NOT NULL DEFAULT (datetime('now')),
    updated_at  TEXT NOT NULL DEFAULT (datetime('now'))
);

-- Blocked workers (§6: blocked_workers)
CREATE TABLE IF NOT EXISTS blocked_workers (
    worker_id   TEXT NOT NULL REFERENCES agents(identity),
    req_spec_id TEXT NOT NULL REFERENCES req_specs(spec_id),
    resolved    INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (worker_id, req_spec_id)
);

-- Approval Specs (§6: approval_specs)
CREATE TABLE IF NOT EXISTS approval_specs (
    spec_id     TEXT PRIMARY KEY,
    project     TEXT NOT NULL,
    repo        TEXT NOT NULL,
    worker_id   TEXT NOT NULL REFERENCES agents(identity),
    issue_ref   TEXT NOT NULL,
    worktree    TEXT NOT NULL REFERENCES worktrees(name),
    summary     TEXT NOT NULL,
    test_results TEXT NOT NULL,
    g3_verified INTEGER,
    critic_status TEXT NOT NULL
        CHECK (critic_status IN ('approved','approved_with_advisory')),
    merge_status TEXT NOT NULL DEFAULT 'pending'
        CHECK (merge_status IN ('pending','merged','failed')),
    artifact_path TEXT,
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
    created_at  TEXT NOT NULL DEFAULT (datetime('now')),
    resolved_at TEXT
);

-- Compiler compliance checks (§6: compiler_checks)
CREATE TABLE IF NOT EXISTS compiler_checks (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    worker_id   TEXT NOT NULL REFERENCES agents(identity),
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

-- Seed the non-project agents
INSERT OR IGNORE INTO agents (identity, role, project) VALUES
    ('supervisor:workflow:01', 'supervisor', NULL),
    ('approver:workflow:01', 'approver', NULL),
    ('critic:workflow:01', 'critic', NULL),
    ('merger:workflow:01', 'merger', NULL);

-- Seed initial project versions
INSERT OR IGNORE INTO project_versions (project) VALUES
    ('AIRL'), ('CairLI'), ('airline'), ('AIRL_castle'), ('airl_kafka_cli'), ('AirTraffic');
