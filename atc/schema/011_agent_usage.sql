-- 011_agent_usage.sql
--
-- Per-turn token usage telemetry. Every Claude Code agent (Director,
-- Supervisor, Worker, Critic, etc.) reports the `usage` block from the
-- end of each turn via a Stop hook; ATC persists the row-level history
-- in `agent_usage` and maintains denormalized running totals on
-- `agents` so the dashboard can read running burn with a single SELECT.
--
-- The row-level table is append-only. `turn_uuid` is the primary dedup
-- key: Claude Code's Stop hook can fire twice per turn when the
-- stop_hook_active path reruns it, and a flaky network path can retry
-- a POST — dedup keeps both harmless.
--
-- We deliberately DO NOT put a FK to `agents(identity)`. An agent row
-- may be deleted or reaped while history should survive, and the
-- reporter's identity is already trusted (bearer-verified).

CREATE TABLE IF NOT EXISTS agent_usage (
    id                          BIGSERIAL PRIMARY KEY,
    identity                    TEXT NOT NULL,
    input_tokens                INTEGER NOT NULL DEFAULT 0,
    output_tokens               INTEGER NOT NULL DEFAULT 0,
    cache_read_input_tokens     INTEGER NOT NULL DEFAULT 0,
    cache_creation_input_tokens INTEGER NOT NULL DEFAULT 0,
    session_id                  TEXT,
    turn_uuid                   TEXT NOT NULL UNIQUE,
    reported_at                 TEXT NOT NULL DEFAULT datetime_now()
);

CREATE INDEX IF NOT EXISTS ix_agent_usage_identity_time
    ON agent_usage (identity, reported_at DESC);

-- Denormalized counters on agents. Dashboard's /api/data query reads
-- these directly — no join against agent_usage needed.
ALTER TABLE agents
    ADD COLUMN IF NOT EXISTS tokens_in_total   BIGINT NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS tokens_out_total  BIGINT NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS turns_total       BIGINT NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS last_usage_at     TEXT;
