-- Migration 010: Unique constraint on (issue_ref, project) in issue_queue
-- Prevents duplicate dispatches when multiple directors on different machines
-- dispatch the same issue to the same project concurrently.
-- The existing UNIQUE(issue_ref, creator_id) constraint remains; this adds
-- cross-creator protection at the project level.
PRAGMA journal_mode=DELETE;

-- Remove pre-existing duplicate (issue_ref, project) rows.
-- Keep the most active row per pair: prefer assigned/completed over queued/cancelled;
-- break ties by MAX(id) so the most recently inserted row wins.
DELETE FROM issue_queue
WHERE id NOT IN (
    SELECT COALESCE(
        MAX(CASE WHEN status IN ('assigned', 'completed') THEN id END),
        MAX(id)
    )
    FROM issue_queue
    GROUP BY issue_ref, project
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_issue_queue ON issue_queue(issue_ref, project);

INSERT OR IGNORE INTO schema_migrations (version) VALUES ('010-issue-queue-dedup');
