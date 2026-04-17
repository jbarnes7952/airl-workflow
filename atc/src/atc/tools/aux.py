"""Phase 9 — auxiliary tools.

Tools:
  audit_log_event(action, target, detail?, actor?)
      Free-form audit_log insert. Any authenticated caller.

  bump_version(project, bump_type, approval_spec, issue_ref)
      Atomic semver bump of project_versions + version_history. Director
      or Merger only.

  register_slack_notification(event_type, entity_id, slack_channel, slack_ts?)
      UPSERT a slack_notifications row keyed by (event_type, entity_id).

  fixpoint_check_record(project, issue_ref, g3_build, stage3_pass, output?)
      Record a Stage-3 fixpoint-build check. On pass, flip any pending
      approval_specs.fixpoint_verified for the same (issue_ref, project).
      Supervisor / Worker / Test-Enforcer only.

  test_enforcement_record(worker_id, issue_ref, status, round=1, ...)
      UPSERT a test_enforcement row. Test-enforcer only. Gates submit().

  ci_failure_record(repo, run_id, head_sha, workflow, conclusion, ...)
      UPSERT a ci_failures row keyed by (repo, run_id). Any authenticated
      caller, though in practice only the CI-watcher agent calls this.

All timestamps are TEXT produced by the `datetime_now()` SQL helper.
Booleans are stored as 0/1 INTEGERs to match the v1-compatible schema.
Multi-write operations are wrapped in a single asyncpg transaction.
"""

from __future__ import annotations

import json
import logging
from typing import Any

import asyncpg
from mcp.server.fastmcp import FastMCP

from atc.context import require_caller

log = logging.getLogger("atc.tools.aux")


_AUDIT_COLUMNS = "id, actor, action, target, detail, logged_at"

_VERSION_HISTORY_COLUMNS = (
    "id, project, from_version, to_version, bump_type, "
    "approval_spec, issue_ref, bumped_at"
)

_SLACK_COLUMNS = (
    "id, event_type, entity_id, slack_ts, slack_channel, sent_at"
)

_FIXPOINT_COLUMNS = (
    "id, project, issue_ref, g3_build, stage3_pass, output, "
    "checked_by, checked_at"
)

_TEST_ENF_COLUMNS = (
    "id, worker_id, issue_ref, te_identity, status, round, "
    "tests_written, failures, artifact_path, user_id, "
    "created_at, updated_at"
)

_CI_FAILURE_COLUMNS = (
    "id, repo, run_id, head_sha, workflow, conclusion, "
    "issue_ref, log_path, detected_at, dispatched_at"
)


def _compute_next_version(
    major: int, minor: int, patch: int, bump_type: str,
) -> tuple[int, int, int]:
    """Semver bump: patch++ / minor++ (patch=0) / major++ (minor=0, patch=0)."""
    if bump_type == "patch":
        return major, minor, patch + 1
    if bump_type == "minor":
        return major, minor + 1, 0
    if bump_type == "major":
        return major + 1, 0, 0
    # Unreachable — validated at the tool boundary — but be defensive.
    raise ValueError(
        f"bump_type must be 'patch','minor','major'; got {bump_type!r}",
    )


def register_tools(mcp: FastMCP, state: Any) -> None:
    """Attach Phase 9 tools to the FastMCP instance. `state` carries the pool."""

    # ────────────────────────── audit_log_event ──────────────────────────

    @mcp.tool()
    async def audit_log_event(
        action: str,
        target: str,
        detail: str | None = None,
        actor: str | None = None,
    ) -> dict[str, Any]:
        """Append a free-form row to audit_log.

        Any authenticated caller may log. If `actor` is omitted, the
        caller's identity is used — so logs can be attributed to the
        actual acting agent even when a script calls on its behalf, but
        can't be anonymously written.
        """
        caller = require_caller()
        effective_actor = actor if actor is not None else caller.identity
        log.info(
            "audit_log_event: actor=%s action=%s target=%s",
            effective_actor, action, target,
        )

        async with state.pool.acquire() as conn:
            row = await conn.fetchrow(
                f"""
                INSERT INTO audit_log (actor, action, target, detail, logged_at)
                VALUES ($1, $2, $3, $4, datetime_now())
                RETURNING {_AUDIT_COLUMNS};
                """,
                effective_actor, action, target, detail,
            )
        return dict(row)

    # ────────────────────────── bump_version ──────────────────────────

    @mcp.tool()
    async def bump_version(
        project: str,
        bump_type: str,
        approval_spec: str,
        issue_ref: str,
    ) -> dict[str, Any]:
        """Atomically bump a project's semver and append to version_history.

        Only a Director or Merger may bump — this is a privileged
        operation because it tags a release. The bump is transactional:
        project_versions is UPDATEd and version_history is INSERTed in a
        single transaction, so there's no window where the history is
        out of sync with the current version.

        Returns {project, from_version, to_version, bump_type}.
        """
        if bump_type not in ("patch", "minor", "major"):
            raise ValueError(
                f"bump_type must be 'patch','minor','major'; got {bump_type!r}",
            )
        caller = require_caller()
        if caller.role not in ("director", "merger"):
            raise PermissionError(
                f"bump_version requires role 'director' or 'merger', "
                f"caller is {caller.role!r}",
            )
        log.info(
            "bump_version: actor=%s project=%s bump=%s spec=%s issue=%s",
            caller.identity, project, bump_type, approval_spec, issue_ref,
        )

        async with state.pool.acquire() as conn:
            async with conn.transaction():
                current = await conn.fetchrow(
                    "SELECT major, minor, patch FROM project_versions "
                    "WHERE project = $1",
                    project,
                )
                if current is None:
                    raise ValueError(
                        f"no project_versions row for project {project!r}",
                    )
                from_major, from_minor, from_patch = (
                    current["major"], current["minor"], current["patch"],
                )
                from_version = f"{from_major}.{from_minor}.{from_patch}"

                to_major, to_minor, to_patch = _compute_next_version(
                    from_major, from_minor, from_patch, bump_type,
                )
                to_version = f"{to_major}.{to_minor}.{to_patch}"

                await conn.execute(
                    """
                    UPDATE project_versions
                       SET major = $2,
                           minor = $3,
                           patch = $4,
                           updated_by = $5,
                           updated_at = datetime_now()
                     WHERE project = $1
                    """,
                    project, to_major, to_minor, to_patch, approval_spec,
                )

                await conn.execute(
                    """
                    INSERT INTO version_history
                        (project, from_version, to_version, bump_type,
                         approval_spec, issue_ref, bumped_at)
                    VALUES ($1, $2, $3, $4, $5, $6, datetime_now())
                    """,
                    project, from_version, to_version, bump_type,
                    approval_spec, issue_ref,
                )

        return {
            "project": project,
            "from_version": from_version,
            "to_version": to_version,
            "bump_type": bump_type,
        }

    # ────────────────────── register_slack_notification ──────────────────────

    @mcp.tool()
    async def register_slack_notification(
        event_type: str,
        entity_id: str,
        slack_channel: str,
        slack_ts: str | None = None,
    ) -> dict[str, Any]:
        """Record (or refresh) a Slack notification for an entity.

        Keyed by (event_type, entity_id) — re-sending a notification for
        the same entity updates the slack_ts/sent_at in place. Any
        authenticated caller may write; in practice the Slack bridge is
        the only writer.
        """
        caller = require_caller()
        log.info(
            "register_slack_notification: actor=%s event=%s entity=%s channel=%s",
            caller.identity, event_type, entity_id, slack_channel,
        )

        async with state.pool.acquire() as conn:
            row = await conn.fetchrow(
                f"""
                INSERT INTO slack_notifications
                    (event_type, entity_id, slack_ts, slack_channel, sent_at)
                VALUES ($1, $2, $3, $4, datetime_now())
                ON CONFLICT (event_type, entity_id) DO UPDATE SET
                    slack_ts      = EXCLUDED.slack_ts,
                    slack_channel = EXCLUDED.slack_channel,
                    sent_at       = datetime_now()
                RETURNING {_SLACK_COLUMNS};
                """,
                event_type, entity_id, slack_ts, slack_channel,
            )
        return dict(row)

    # ──────────────────────── fixpoint_check_record ────────────────────────

    @mcp.tool()
    async def fixpoint_check_record(
        project: str,
        issue_ref: str,
        g3_build: str,
        stage3_pass: bool,
        output: str | None = None,
    ) -> dict[str, Any]:
        """Record a Stage-3 fixpoint-build check and — if it passed —
        mark the corresponding pending approval_spec as fixpoint_verified.

        Supervisor / Worker / Test-enforcer only: these are the only
        roles authorized to certify a fixpoint build. Booleans travel as
        0/1 INTEGERs per the schema's CHECK.

        If `stage3_pass` is True we opportunistically flip
        approval_specs.fixpoint_verified=1 for any matching pending spec
        — there may be no such spec yet (a Worker can record the check
        before submit()), and that's fine: it's a best-effort tag, not
        a precondition.
        """
        caller = require_caller()
        if caller.role not in ("supervisor", "worker", "test-enforcer"):
            raise PermissionError(
                f"fixpoint_check_record requires role 'supervisor', 'worker', "
                f"or 'test-enforcer'; caller is {caller.role!r}",
            )
        log.info(
            "fixpoint_check_record: actor=%s project=%s issue=%s "
            "build=%s pass=%s",
            caller.identity, project, issue_ref, g3_build, stage3_pass,
        )

        stage3_pass_int = 1 if stage3_pass else 0

        async with state.pool.acquire() as conn:
            async with conn.transaction():
                row = await conn.fetchrow(
                    f"""
                    INSERT INTO fixpoint_checks
                        (project, issue_ref, g3_build, stage3_pass,
                         output, checked_by, checked_at)
                    VALUES ($1, $2, $3, $4, $5, $6, datetime_now())
                    RETURNING {_FIXPOINT_COLUMNS};
                    """,
                    project, issue_ref, g3_build, stage3_pass_int,
                    output, caller.identity,
                )

                if stage3_pass:
                    # No-op if no pending spec exists yet — the Worker
                    # may record the fixpoint check before submitting.
                    await conn.execute(
                        """
                        UPDATE approval_specs
                           SET fixpoint_verified = 1
                         WHERE issue_ref = $1
                           AND project = $2
                           AND merge_status = 'pending'
                        """,
                        issue_ref, project,
                    )

        return dict(row)

    # ──────────────────────── test_enforcement_record ────────────────────────

    @mcp.tool()
    async def test_enforcement_record(
        worker_id: str,
        issue_ref: str,
        status: str,
        round: int = 1,
        tests_written: str | None = None,
        failures: str | None = None,
        artifact_path: str | None = None,
    ) -> dict[str, Any]:
        """UPSERT a test_enforcement row. Test-enforcer only.

        The row is keyed by (worker_id, issue_ref, user_id='default').
        Rounds bump upward as the Enforcer sends work back to the
        Worker; the latest state of each (worker, issue) pair lives on
        the single row — we don't keep history rows here (the audit
        trail lives in audit_log if needed).

        `status` must be one of 'pending','passed','sent-back' — matches
        the schema CHECK so we fail fast rather than surface a pg error.
        """
        caller = require_caller(role="test-enforcer")
        if status not in ("pending", "passed", "sent-back"):
            raise ValueError(
                f"status must be 'pending','passed','sent-back'; got {status!r}",
            )
        log.info(
            "test_enforcement_record: te=%s worker=%s issue=%s status=%s round=%d",
            caller.identity, worker_id, issue_ref, status, round,
        )

        async with state.pool.acquire() as conn:
            row = await conn.fetchrow(
                f"""
                INSERT INTO test_enforcement
                    (worker_id, issue_ref, te_identity, status, round,
                     tests_written, failures, artifact_path,
                     user_id, created_at, updated_at)
                VALUES ($1, $2, $3, $4, $5, $6, $7, $8,
                        'default', datetime_now(), datetime_now())
                ON CONFLICT (worker_id, issue_ref, user_id) DO UPDATE SET
                    te_identity   = EXCLUDED.te_identity,
                    status        = EXCLUDED.status,
                    round         = EXCLUDED.round,
                    tests_written = EXCLUDED.tests_written,
                    failures      = EXCLUDED.failures,
                    artifact_path = EXCLUDED.artifact_path,
                    updated_at    = datetime_now()
                RETURNING {_TEST_ENF_COLUMNS};
                """,
                worker_id, issue_ref, caller.identity, status, round,
                tests_written, failures, artifact_path,
            )
        return dict(row)

    # ────────────────────────── ci_failure_record ──────────────────────────

    @mcp.tool()
    async def ci_failure_record(
        repo: str,
        run_id: str,
        head_sha: str,
        workflow: str,
        conclusion: str,
        issue_ref: str | None = None,
        log_path: str | None = None,
    ) -> dict[str, Any]:
        """UPSERT a ci_failures row. Any authenticated caller.

        Keyed by the UNIQUE (repo, run_id). Re-recording the same run
        updates the mutable fields (head_sha/workflow/conclusion/
        issue_ref/log_path and dispatched_at) — `detected_at` sticks to
        the first observation so we can still see how long a run sat
        before being re-examined.
        """
        caller = require_caller()
        log.info(
            "ci_failure_record: actor=%s repo=%s run=%s sha=%s "
            "workflow=%s conclusion=%s",
            caller.identity, repo, run_id, head_sha, workflow, conclusion,
        )

        async with state.pool.acquire() as conn:
            row = await conn.fetchrow(
                f"""
                INSERT INTO ci_failures
                    (repo, run_id, head_sha, workflow, conclusion,
                     issue_ref, log_path, detected_at, dispatched_at)
                VALUES ($1, $2, $3, $4, $5, $6, $7, datetime_now(), NULL)
                ON CONFLICT (repo, run_id) DO UPDATE SET
                    head_sha      = EXCLUDED.head_sha,
                    workflow      = EXCLUDED.workflow,
                    conclusion    = EXCLUDED.conclusion,
                    issue_ref     = EXCLUDED.issue_ref,
                    log_path      = EXCLUDED.log_path,
                    dispatched_at = datetime_now()
                RETURNING {_CI_FAILURE_COLUMNS};
                """,
                repo, run_id, head_sha, workflow, conclusion,
                issue_ref, log_path,
            )
        return dict(row)


__all__ = ["register_tools"]
