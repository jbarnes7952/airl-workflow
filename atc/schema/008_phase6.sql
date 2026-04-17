-- ATC v2 Phase 6 — approval chain (Worker submit → Critic review →
-- Approver route → Merger squash-merge).
-- Applies on top of 001..007.
--
-- Two small changes to approval_specs:
--   1. Add `approver_signed_off` flag — Critic approves, but the Merger
--      must see the Approver's explicit sign-off before merging. Without
--      a dedicated column the Approver's `approve()` would be
--      audit-log-only, which the Merger can't query cheaply.
--   2. Widen `critic_status` CHECK to include 'pending' and 'blocked' so
--      `submit()` can insert the row before the Critic has reviewed it,
--      and `critic_review(status='blocked')` has a terminal value.
--
-- No new tables — escalations, req_specs, blocked_workers, audit_log,
-- agent_events all already exist.

BEGIN;

-- ── approver sign-off flag ──────────────────────────────────────────
ALTER TABLE approval_specs
    ADD COLUMN IF NOT EXISTS approver_signed_off INTEGER NOT NULL DEFAULT 0;


-- ── widen critic_status values ──────────────────────────────────────
-- The original CHECK was defined inline on CREATE TABLE, so PostgreSQL
-- named it `approval_specs_critic_status_check` automatically.
ALTER TABLE approval_specs
    DROP CONSTRAINT IF EXISTS approval_specs_critic_status_check;

ALTER TABLE approval_specs
    ADD CONSTRAINT approval_specs_critic_status_check
    CHECK (critic_status IN ('pending','approved','approved_with_advisory','blocked'));


INSERT INTO schema_migrations (version) VALUES ('atc-008-phase6')
ON CONFLICT DO NOTHING;

COMMIT;
