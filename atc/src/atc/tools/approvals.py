"""Phase 6 — approval chain from Worker submission through Merger.

The v1 workflow's approval chain, reified as server-side MCP tools:

    Worker → (Supervisor) submit()            → approval_specs row (pending)
    Critic             critic_review()        → approval_specs.critic_status
    Approver           approve()              → approver_signed_off=1 + signal Merger
    Approver           request_fix()          → signal Supervisor (re-spawn Worker)
    Approver           escalate()             → escalations row + signal Supervisor
    Merger             merge_approved()       → merge_status='merged' + signal Supervisor
    Merger             record_merge_failure() → merge_status='failed' + signal Supervisor
    Merger / Approver  revert()               → audit-log only
    Merger             cascade()              → audit-log (downstream dispatch is Phase 7)
    Director           unblock()              → req_specs.status='completed' + signal
                                                blocked Workers

Role restrictions are enforced via `require_caller(role=...)`:

    submit                 supervisor   (submits on behalf of its Worker)
    critic_review          critic
    approve                approver | director | supervisor
    request_fix            approver
    escalate               approver
    merge_approved         merger | director | supervisor
    record_merge_failure   merger
    revert                 merger OR approver
    cascade                merger
    unblock                director

Signaling uses the Phase 5 `agent_events` table directly — we INSERT a row
inline rather than importing from `signals.py`, because emitting an event
to an agent other than the caller (e.g. Approver → Merger) isn't what the
signals module's tool-handlers are shaped for. The same table, same
contract, same consumers; only the provenance of the row differs.

All significant writes also land in `audit_log` for offline review.
"""

from __future__ import annotations

import json
import logging
import uuid
from typing import Any

import asyncpg
from mcp.server.fastmcp import FastMCP

from atc.context import require_caller
from atc.tools.queue import is_infra_repo

log = logging.getLogger("atc.tools.approvals")


_APPROVAL_COLUMNS = (
    "spec_id, project, repo, worker_id, issue_ref, worktree, summary, "
    "test_results, g3_verified, fixpoint_verified, critic_status, "
    "merge_status, approver_signed_off, artifact_path, user_id, created_at"
)

_ESCALATION_COLUMNS = (
    "report_id, submission_type, worker_id, issue_ref, reason, "
    "critic_category, recommended_action, resolution_status, "
    "artifact_path, user_id, created_at, resolved_at"
)


# ───────────────────────── helpers ─────────────────────────


async def _next_sequence(
    conn: asyncpg.Connection,
    sequence_name: str,
    user_id: str = "default",
) -> int:
    """Atomic increment of an id_sequences counter. Duplicates queue.next_sequence
    logic so we can do it inside a transaction the caller already owns."""
    next_value = await conn.fetchval(
        """
        UPDATE id_sequences
           SET next_value = next_value + 1
         WHERE sequence_name = $1 AND user_id = $2
        RETURNING next_value
        """,
        sequence_name, user_id,
    )
    if next_value is None:
        raise ValueError(
            f"no sequence named {sequence_name!r} for user_id={user_id!r}",
        )
    return int(next_value)


async def _audit(
    conn: asyncpg.Connection,
    actor: str,
    action: str,
    target: str,
    detail: dict[str, Any] | None = None,
) -> None:
    await conn.execute(
        "INSERT INTO audit_log (actor, action, target, detail, logged_at) "
        "VALUES ($1, $2, $3, $4, datetime_now())",
        actor, action, target,
        json.dumps(detail) if detail is not None else None,
    )


async def _emit_event(
    conn: asyncpg.Connection,
    from_identity: str,
    to_identity: str,
    event_type: str,
    payload: dict[str, Any] | None = None,
) -> str:
    """Insert a row into agent_events. Returns the new event_id. Caller
    must have already verified the recipient exists."""
    event_id = str(uuid.uuid4())
    await conn.execute(
        """
        INSERT INTO agent_events
            (event_id, from_identity, to_identity, event_type,
             payload, status, created_at)
        VALUES ($1, $2, $3, $4, $5::jsonb, 'pending', datetime_now())
        """,
        event_id, from_identity, to_identity, event_type,
        json.dumps(payload or {}),
    )
    return event_id


async def _find_active_merger(conn: asyncpg.Connection) -> str | None:
    """Return the identity of any active Merger, or None if no one is on duty."""
    return await conn.fetchval(
        "SELECT identity FROM agents "
        "WHERE role='merger' AND status='active' "
        "ORDER BY created_at ASC LIMIT 1",
    )


async def _find_worker_parent(
    conn: asyncpg.Connection,
    worker_id: str,
) -> str | None:
    """A Worker's parent is its Supervisor. Used to route signals back up."""
    return await conn.fetchval(
        "SELECT parent_identity FROM agents WHERE identity = $1",
        worker_id,
    )


async def _merge_approved_impl(
    pool: asyncpg.Pool,
    caller_identity: str,
    spec_id: str,
    merge_commit_sha: str | None = None,
) -> dict[str, Any]:
    """Record a squash-merge for an approved spec. Extracted from the MCP tool
    handler so DB-backed tests can exercise the SQL without standing up a
    FastMCP + auth middleware harness."""
    async with pool.acquire() as conn:
        async with conn.transaction():
            existing = await conn.fetchrow(
                "SELECT merge_status, approver_signed_off, worker_id, "
                "       worktree, issue_ref, project "
                "FROM approval_specs WHERE spec_id = $1",
                spec_id,
            )
            if existing is None:
                raise ValueError(f"no approval_spec with id {spec_id!r}")
            if existing["merge_status"] != "pending":
                raise ValueError(
                    f"cannot merge {spec_id!r}: merge_status is "
                    f"{existing['merge_status']!r}, need 'pending'",
                )
            if existing["approver_signed_off"] != 1:
                raise ValueError(
                    f"cannot merge {spec_id!r}: approver has not signed off",
                )

            row = await conn.fetchrow(
                f"""
                UPDATE approval_specs
                   SET merge_status = 'merged'
                 WHERE spec_id = $1
                RETURNING {_APPROVAL_COLUMNS};
                """,
                spec_id,
            )

            await conn.execute(
                "UPDATE worktrees "
                "   SET status = 'merged', updated_at = datetime_now() "
                " WHERE name = $1",
                existing["worktree"],
            )

            queue_row_closed = await conn.fetchval(
                "UPDATE issue_queue "
                "   SET status = 'completed', updated_at = datetime_now() "
                " WHERE project = $1 AND issue_ref = $2 "
                "   AND status IN ('queued', 'assigned') "
                " RETURNING id",
                existing["project"], existing["issue_ref"],
            )

            supervisor_identity = await _find_worker_parent(
                conn, existing["worker_id"],
            )
            supervisor_notified = False
            if supervisor_identity is not None:
                await _emit_event(
                    conn,
                    from_identity=caller_identity,
                    to_identity=supervisor_identity,
                    event_type="merged",
                    payload={
                        "spec_id": spec_id,
                        "merge_commit_sha": merge_commit_sha,
                    },
                )
                supervisor_notified = True

            await _audit(
                conn, caller_identity, "merge_approved", spec_id,
                {
                    "merge_commit_sha": merge_commit_sha,
                    "worktree": existing["worktree"],
                    "supervisor_notified": supervisor_notified,
                    "queue_row_closed": queue_row_closed,
                },
            )

    return {
        **dict(row),
        "merge_commit_sha": merge_commit_sha,
        "supervisor_notified": supervisor_notified,
        "queue_row_closed": queue_row_closed,
    }


# ───────────────────────── register_tools ─────────────────────────


def register_tools(mcp: FastMCP, state: Any) -> None:
    """Attach Phase 6 tools to the FastMCP instance. `state` carries the pool."""

    # ────────────────────────── submit ──────────────────────────

    @mcp.tool()
    async def submit(
        worker_id: str,
        issue_ref: str,
        summary: str,
        test_results: str,
        bump_type: str = "patch",
        fixpoint_verified: bool = False,
        g3_verified: bool = False,
    ) -> dict[str, Any]:
        """Supervisor submits a Worker's completed work for approval.

        The v1 rule: the Supervisor submits on behalf of its Worker — this
        gives the server a natural serialization point (one Supervisor per
        project) and keeps Workers from racing each other into the queue.

        Preconditions:
          • matching test_enforcement row with status='passed' for
            (worker_id, issue_ref). This is the Phase 9 gate, moved
            server-side so Workers can't sneak around it.
          • an active worktree registered for (worker_id, issue_ref).

        Generates SUB-NNNN via the id_sequences counter. Inserts the
        approval_specs row with critic_status='pending' so it's visible to
        the Critic before any review has happened.
        """
        caller = require_caller(role="supervisor")
        if bump_type not in ("patch", "minor", "major"):
            raise ValueError(
                f"bump_type must be one of 'patch','minor','major'; got {bump_type!r}",
            )

        log.info(
            "submit: supervisor=%s worker=%s issue=%s bump=%s",
            caller.identity, worker_id, issue_ref, bump_type,
        )

        async with state.pool.acquire() as conn:
            async with conn.transaction():
                # 1) Locate the Worker's active worktree.
                wt = await conn.fetchrow(
                    "SELECT name, repo FROM worktrees "
                    "WHERE worker_id = $1 AND issue_ref = $2 AND status = 'active' "
                    "LIMIT 1",
                    worker_id, issue_ref,
                )
                if wt is None:
                    raise ValueError(
                        f"no active worktree for worker={worker_id!r} "
                        f"issue={issue_ref!r}",
                    )

                # 2) Worker's project lives on the agents row.
                project = await conn.fetchval(
                    "SELECT project FROM agents WHERE identity = $1",
                    worker_id,
                )
                if project is None:
                    raise ValueError(
                        f"no registered worker with identity {worker_id!r}",
                    )

                # 3) Phase 9 gate: test-enforcement must have passed —
                # except for orchestration/infra repos (repos.yaml
                # `infra_repo: true`), which don't fit the AIRL
                # happy/sad-path test model and would otherwise be
                # unable to submit at all (a Supervisor can't mint its
                # own test-enforcer token to record passage).
                if not is_infra_repo(project):
                    te_status = await conn.fetchval(
                        "SELECT status FROM test_enforcement "
                        "WHERE worker_id = $1 AND issue_ref = $2 "
                        "ORDER BY round DESC LIMIT 1",
                        worker_id, issue_ref,
                    )
                    if te_status != "passed":
                        raise ValueError(
                            f"cannot submit: test_enforcement for worker={worker_id!r} "
                            f"issue={issue_ref!r} is {te_status!r}, need 'passed'",
                        )

                # 4) Allocate the submission id.
                seq = await _next_sequence(conn, "SUB")
                spec_id = f"SUB-{seq:04d}"

                # 5) Insert the approval_specs row in the 'pending' state.
                row = await conn.fetchrow(
                    f"""
                    INSERT INTO approval_specs
                        (spec_id, project, repo, worker_id, issue_ref,
                         worktree, summary, test_results,
                         g3_verified, fixpoint_verified,
                         critic_status, merge_status,
                         approver_signed_off, user_id, created_at)
                    VALUES ($1, $2, $3, $4, $5,
                            $6, $7, $8,
                            $9, $10,
                            'pending', 'pending',
                            0, 'default', datetime_now())
                    RETURNING {_APPROVAL_COLUMNS};
                    """,
                    spec_id, project, wt["repo"], worker_id, issue_ref,
                    wt["name"], summary, test_results,
                    1 if g3_verified else 0,
                    1 if fixpoint_verified else 0,
                )

                await _audit(
                    conn, caller.identity, "submit", spec_id,
                    {
                        "worker_id": worker_id,
                        "issue_ref": issue_ref,
                        "bump_type": bump_type,
                        "g3_verified": g3_verified,
                        "fixpoint_verified": fixpoint_verified,
                    },
                )
        return dict(row)

    # ────────────────────────── critic_review ──────────────────────────

    @mcp.tool()
    async def critic_review(
        spec_id: str,
        status: str,
        notes: str,
        findings: list[dict[str, Any]] | None = None,
    ) -> dict[str, Any]:
        """Critic records its verdict on an approval_specs row.

        Allowed `status` values:
          • 'approved'                — unconditional OK
          • 'approved_with_advisory'  — OK with non-blocking notes
          • 'blocked'                 — Critic is unwilling to approve;
                                        the Approver must escalate() from
                                        here. This tool records the verdict
                                        and the findings but does NOT open
                                        an escalation on its own — by
                                        Phase-6 protocol the Critic speaks
                                        only to the Approver, who decides
                                        the routing.

        Findings land in the audit_log `detail` JSON so there's a durable
        record of what the Critic saw.
        """
        caller = require_caller(role="critic")
        if status not in ("approved", "approved_with_advisory", "blocked"):
            raise ValueError(
                f"status must be 'approved', 'approved_with_advisory', "
                f"or 'blocked'; got {status!r}",
            )

        log.info(
            "critic_review: critic=%s spec=%s status=%s findings=%d",
            caller.identity, spec_id, status, len(findings or []),
        )

        async with state.pool.acquire() as conn:
            async with conn.transaction():
                row = await conn.fetchrow(
                    f"""
                    UPDATE approval_specs
                       SET critic_status = $2
                     WHERE spec_id = $1
                    RETURNING {_APPROVAL_COLUMNS};
                    """,
                    spec_id, status,
                )
                if row is None:
                    raise ValueError(f"no approval_spec with id {spec_id!r}")

                await _audit(
                    conn, caller.identity, "critic_review", spec_id,
                    {
                        "status": status,
                        "notes": notes,
                        "findings": findings or [],
                    },
                )
        return dict(row)

    # ────────────────────────── approve ──────────────────────────

    @mcp.tool()
    async def approve(spec_id: str) -> dict[str, Any]:
        """Approver signs off on a Critic-approved spec and rings the Merger.

        Requires the spec's critic_status in ('approved','approved_with_advisory')
        and merge_status='pending'. Sets approver_signed_off=1. Signals the
        oldest active Merger via agent_events if one exists; otherwise the
        row is queued and the Merger will discover it when they come on
        duty (they're expected to `query_approvals` at startup — or a
        future tool does that for them).
        """
        caller = require_caller()
        if caller.role not in ("approver", "director", "supervisor"):
            raise PermissionError(
                f"approve requires role 'approver', 'director', or 'supervisor', "
                f"caller is {caller.role!r}",
            )
        log.info("approve: approver=%s spec=%s", caller.identity, spec_id)

        async with state.pool.acquire() as conn:
            async with conn.transaction():
                existing = await conn.fetchrow(
                    "SELECT critic_status, merge_status, approver_signed_off "
                    "FROM approval_specs WHERE spec_id = $1",
                    spec_id,
                )
                if existing is None:
                    raise ValueError(f"no approval_spec with id {spec_id!r}")
                if existing["critic_status"] not in (
                    "approved", "approved_with_advisory",
                ):
                    raise ValueError(
                        f"cannot approve {spec_id!r}: critic_status is "
                        f"{existing['critic_status']!r}, need 'approved' "
                        f"or 'approved_with_advisory'",
                    )
                if existing["merge_status"] != "pending":
                    raise ValueError(
                        f"cannot approve {spec_id!r}: merge_status is "
                        f"{existing['merge_status']!r}, need 'pending'",
                    )

                row = await conn.fetchrow(
                    f"""
                    UPDATE approval_specs
                       SET approver_signed_off = 1
                     WHERE spec_id = $1
                    RETURNING {_APPROVAL_COLUMNS};
                    """,
                    spec_id,
                )

                merger_identity = await _find_active_merger(conn)
                merger_notified = False
                if merger_identity is not None:
                    await _emit_event(
                        conn,
                        from_identity=caller.identity,
                        to_identity=merger_identity,
                        event_type="approval_ready",
                        payload={"spec_id": spec_id},
                    )
                    merger_notified = True

                await _audit(
                    conn, caller.identity, "approve", spec_id,
                    {"merger_notified": merger_notified,
                     "merger_identity": merger_identity},
                )

        return {**dict(row), "merger_notified": merger_notified}

    # ────────────────────────── request_fix ──────────────────────────

    @mcp.tool()
    async def request_fix(
        spec_id: str,
        notes: str,
        fix_items: list[str],
    ) -> dict[str, Any]:
        """Approver asks the Supervisor to respawn the Worker with fix items.

        By design this does NOT mutate approval_specs — the spec stays
        around as an audit artifact, and the Supervisor's next round of
        work will produce a fresh SUB-NNNN. The Supervisor learns of the
        request via an `agent_events` row with type='fix_request'.
        """
        caller = require_caller(role="approver")
        if not isinstance(fix_items, list) or not fix_items:
            raise ValueError("fix_items must be a non-empty list of strings")
        log.info(
            "request_fix: approver=%s spec=%s items=%d",
            caller.identity, spec_id, len(fix_items),
        )

        async with state.pool.acquire() as conn:
            async with conn.transaction():
                row = await conn.fetchrow(
                    "SELECT worker_id, project FROM approval_specs "
                    "WHERE spec_id = $1",
                    spec_id,
                )
                if row is None:
                    raise ValueError(f"no approval_spec with id {spec_id!r}")

                supervisor_identity = await _find_worker_parent(
                    conn, row["worker_id"],
                )
                supervisor_notified = False
                if supervisor_identity is not None:
                    await _emit_event(
                        conn,
                        from_identity=caller.identity,
                        to_identity=supervisor_identity,
                        event_type="fix_request",
                        payload={
                            "spec_id": spec_id,
                            "fix_items": fix_items,
                            "notes": notes,
                        },
                    )
                    supervisor_notified = True

                await _audit(
                    conn, caller.identity, "request_fix", spec_id,
                    {
                        "fix_items": fix_items,
                        "notes": notes,
                        "supervisor_identity": supervisor_identity,
                        "supervisor_notified": supervisor_notified,
                    },
                )

        return {
            "spec_id": spec_id,
            "supervisor_notified": supervisor_notified,
            "fix_items": list(fix_items),
        }

    # ────────────────────────── escalate ──────────────────────────

    @mcp.tool()
    async def escalate(
        worker_id: str,
        issue_ref: str,
        reason: str,
        critic_category: str | None = None,
        recommended_action: str | None = None,
        submission_type: str = "code_change",
    ) -> dict[str, Any]:
        """Approver opens a formal escalation (ESC-NNNN) and pings the Supervisor.

        `reason` is constrained by the escalations CHECK to
        ('critic_block','extensive_rework','cross_repo','rejection').
        `recommended_action`, when non-null, must be one of
        ('re_scope','cancel','re_assign','user_decision').
        `submission_type` is ('code_change','req_spec') — the latter for
        upstream requirement-spec escalations.
        """
        caller = require_caller(role="approver")
        log.info(
            "escalate: approver=%s worker=%s issue=%s reason=%s",
            caller.identity, worker_id, issue_ref, reason,
        )

        async with state.pool.acquire() as conn:
            async with conn.transaction():
                seq = await _next_sequence(conn, "ESC")
                report_id = f"ESC-{seq:04d}"

                try:
                    row = await conn.fetchrow(
                        f"""
                        INSERT INTO escalations
                            (report_id, submission_type, worker_id, issue_ref,
                             reason, critic_category, recommended_action,
                             resolution_status, user_id, created_at)
                        VALUES ($1, $2, $3, $4, $5, $6, $7,
                                'open', 'default', datetime_now())
                        RETURNING {_ESCALATION_COLUMNS};
                        """,
                        report_id, submission_type, worker_id, issue_ref,
                        reason, critic_category, recommended_action,
                    )
                except asyncpg.CheckViolationError as exc:
                    raise ValueError(
                        f"escalations CHECK violation "
                        f"(reason={reason!r}, submission_type={submission_type!r}, "
                        f"recommended_action={recommended_action!r}): {exc}",
                    ) from exc

                supervisor_identity = await _find_worker_parent(conn, worker_id)
                supervisor_notified = False
                if supervisor_identity is not None:
                    await _emit_event(
                        conn,
                        from_identity=caller.identity,
                        to_identity=supervisor_identity,
                        event_type="escalation",
                        payload={
                            "report_id": report_id,
                            "reason": reason,
                            "recommended_action": recommended_action,
                        },
                    )
                    supervisor_notified = True

                await _audit(
                    conn, caller.identity, "escalate", report_id,
                    {
                        "worker_id": worker_id,
                        "issue_ref": issue_ref,
                        "reason": reason,
                        "critic_category": critic_category,
                        "recommended_action": recommended_action,
                        "supervisor_notified": supervisor_notified,
                    },
                )

        return {**dict(row), "supervisor_notified": supervisor_notified}

    # ────────────────────────── merge_approved ──────────────────────────

    @mcp.tool()
    async def merge_approved(
        spec_id: str,
        merge_commit_sha: str | None = None,
    ) -> dict[str, Any]:
        """Merger records a successful squash-merge for an approved spec.

        Requires merge_status='pending' AND approver_signed_off=1 — a Critic
        approval alone is not sufficient; the Approver must have explicitly
        signed off. Flips merge_status to 'merged', marks the worktree
        'merged' too, and signals the Worker's Supervisor.
        """
        caller = require_caller()
        if caller.role not in ("merger", "director", "supervisor"):
            raise PermissionError(
                f"merge_approved requires role 'merger', 'director', or 'supervisor', "
                f"caller is {caller.role!r}",
            )
        log.info(
            "merge_approved: merger=%s spec=%s sha=%s",
            caller.identity, spec_id, merge_commit_sha,
        )
        return await _merge_approved_impl(
            state.pool, caller.identity, spec_id, merge_commit_sha,
        )

    # ────────────────────────── record_merge_failure ──────────────────────────

    @mcp.tool()
    async def record_merge_failure(
        spec_id: str,
        reason: str,
    ) -> dict[str, Any]:
        """Merger records that a squash-merge failed (conflict, CI guard, etc)."""
        caller = require_caller(role="merger")
        log.info(
            "record_merge_failure: merger=%s spec=%s reason=%s",
            caller.identity, spec_id, reason,
        )

        async with state.pool.acquire() as conn:
            async with conn.transaction():
                existing = await conn.fetchrow(
                    "SELECT worker_id FROM approval_specs WHERE spec_id = $1",
                    spec_id,
                )
                if existing is None:
                    raise ValueError(f"no approval_spec with id {spec_id!r}")

                row = await conn.fetchrow(
                    f"""
                    UPDATE approval_specs
                       SET merge_status = 'failed'
                     WHERE spec_id = $1
                    RETURNING {_APPROVAL_COLUMNS};
                    """,
                    spec_id,
                )

                supervisor_identity = await _find_worker_parent(
                    conn, existing["worker_id"],
                )
                supervisor_notified = False
                if supervisor_identity is not None:
                    await _emit_event(
                        conn,
                        from_identity=caller.identity,
                        to_identity=supervisor_identity,
                        event_type="merge_failed",
                        payload={"spec_id": spec_id, "reason": reason},
                    )
                    supervisor_notified = True

                await _audit(
                    conn, caller.identity, "record_merge_failure", spec_id,
                    {"reason": reason,
                     "supervisor_notified": supervisor_notified},
                )

        return {
            **dict(row),
            "reason": reason,
            "supervisor_notified": supervisor_notified,
        }

    # ────────────────────────── revert ──────────────────────────

    @mcp.tool()
    async def revert(
        spec_id: str,
        revert_commit_sha: str,
        reason: str,
    ) -> dict[str, Any]:
        """Merger or Approver records that a merged change was reverted.

        Audit-only: we don't walk approval_specs back to a non-merged state.
        The history of (merge, revert) is recoverable from audit_log and
        from the Git log itself. The spec stays 'merged' — reverts are
        a separate axis from the approval-chain state machine.
        """
        caller = require_caller()
        if caller.role not in ("merger", "approver"):
            raise PermissionError(
                f"revert requires role 'merger' or 'approver', "
                f"caller is {caller.role!r}",
            )
        log.info(
            "revert: actor=%s spec=%s sha=%s reason=%s",
            caller.identity, spec_id, revert_commit_sha, reason,
        )

        async with state.pool.acquire() as conn:
            exists = await conn.fetchval(
                "SELECT 1 FROM approval_specs WHERE spec_id = $1", spec_id,
            )
            if not exists:
                raise ValueError(f"no approval_spec with id {spec_id!r}")
            logged_at = await conn.fetchval("SELECT datetime_now()")
            await _audit(
                conn, caller.identity, "revert", spec_id,
                {"revert_commit_sha": revert_commit_sha, "reason": reason},
            )

        return {
            "spec_id": spec_id,
            "revert_sha": revert_commit_sha,
            "reason": reason,
            "logged_at": logged_at,
        }

    # ────────────────────────── cascade ──────────────────────────

    @mcp.tool()
    async def cascade(
        project: str,
        triggered_by_spec_id: str,
    ) -> dict[str, Any]:
        """Merger requests downstream rebuilds for a project's dependents.

        Phase 6 only records the request. A future dependencies table will
        feed actual downstream dispatch; for now the returned
        `downstream_repos` is always empty and this tool exists to let the
        Merger's playbook include a `cascade()` call without referencing
        a not-yet-existing API.
        """
        caller = require_caller(role="merger")
        log.info(
            "cascade: merger=%s project=%s triggered_by=%s",
            caller.identity, project, triggered_by_spec_id,
        )

        # Hardcoded empty list — a future migration adds a dependencies table.
        downstream_repos: list[str] = []

        async with state.pool.acquire() as conn:
            await _audit(
                conn, caller.identity, "cascade", project,
                {
                    "triggered_by_spec_id": triggered_by_spec_id,
                    "downstream_repos": downstream_repos,
                    "note": ("cascade requested, no downstream dependencies "
                             "configured"),
                },
            )

        return {
            "project": project,
            "downstream_repos": downstream_repos,
            "triggered_by_spec_id": triggered_by_spec_id,
        }

    # ────────────────────────── unblock ──────────────────────────

    @mcp.tool()
    async def unblock(req_spec_id: str) -> dict[str, Any]:
        """Director marks a requirement-spec complete and wakes blocked Workers.

        Flips req_specs.status → 'completed', blocked_workers.resolved → 1,
        and agents.status from 'blocked' → 'active' for each Worker that
        was waiting on this req_spec. Each Worker receives an
        `event_type='unblock'` event so their wait_for_event() loops
        return promptly.
        """
        caller = require_caller(role="director")
        log.info("unblock: director=%s req_spec=%s", caller.identity, req_spec_id)

        async with state.pool.acquire() as conn:
            async with conn.transaction():
                req_row = await conn.fetchrow(
                    "UPDATE req_specs "
                    "   SET status = 'completed', updated_at = datetime_now() "
                    " WHERE spec_id = $1 "
                    "RETURNING spec_id, status",
                    req_spec_id,
                )
                if req_row is None:
                    raise ValueError(f"no req_spec with id {req_spec_id!r}")

                worker_rows = await conn.fetch(
                    "SELECT worker_id FROM blocked_workers "
                    "WHERE req_spec_id = $1 AND resolved = 0",
                    req_spec_id,
                )
                unblocked_workers = [r["worker_id"] for r in worker_rows]

                if unblocked_workers:
                    await conn.execute(
                        "UPDATE blocked_workers SET resolved = 1 "
                        "WHERE req_spec_id = $1 AND resolved = 0",
                        req_spec_id,
                    )
                    await conn.execute(
                        "UPDATE agents "
                        "   SET status = 'active', updated_at = datetime_now() "
                        " WHERE identity = ANY($1::text[]) "
                        "   AND status = 'blocked'",
                        unblocked_workers,
                    )
                    for wid in unblocked_workers:
                        # Some of these workers may already be unregistered;
                        # skip rather than FK-violate.
                        worker_exists = await conn.fetchval(
                            "SELECT 1 FROM agents WHERE identity = $1", wid,
                        )
                        if worker_exists:
                            await _emit_event(
                                conn,
                                from_identity=caller.identity,
                                to_identity=wid,
                                event_type="unblock",
                                payload={"req_spec_id": req_spec_id},
                            )

                await _audit(
                    conn, caller.identity, "unblock", req_spec_id,
                    {
                        "unblocked_workers": unblocked_workers,
                        "count": len(unblocked_workers),
                    },
                )

        return {
            "req_spec_id": req_spec_id,
            "unblocked_workers": unblocked_workers,
            "count": len(unblocked_workers),
        }
