"""Phase 4 — issue queue, dispatch routing, worktree lifecycle.

Tools:
  intake_issue(forge, forge_issue_number, forge_repo, forge_url, title, body,
               image_desc?, creator_id='default')
      — UPSERT into gh_issues (dedup by (gh_issue_number, gh_repo)).
  dispatch_issue(project, issue_ref, title, priority=50, arch_constraint?,
                 job_type='implement')
      — Director pushes a new row into issue_queue; per-repo priority from
        repos.yaml overrides the default when the caller hasn't specified one.
  claim_issue(issue_ref, worker_user_id?)
      — Supervisor flips a queued row to 'assigned'.
  close_queue_row(issue_ref, project?, reason='manual',
                  final_status='completed')
      — Director marks a single queued/assigned row terminal, used for
        rows orphaned by out-of-band merges.
  reconcile_queue(issue_refs, project?, reason='commit_landed')
      — Director bulk-closes a batch of stale rows; tolerant of
        missing/terminal refs (they go in `skipped`, not a raise).
  query_queue(status='queued', project?, limit=100)
      — read the queue; status='all' drops the filter.
  query_supervisor_ownership(project)
      — who currently owns a project's Supervisor slot, if anyone.
  next_sequence(sequence_name, user_id='default')
      — atomic counter for generated artifact IDs (SUB/ESC/REQ/APPROVE/SPEC/TE).
  create_worktree(name, repo, issue_ref, worker_id)
      — Supervisor or the Worker itself registers a new worktree row.
  update_worktree_status(name, status)
      — Worker/Supervisor/Merger move a worktree through its lifecycle.
  query_worktrees(status='active', project?)
      — list worktrees; status='all' drops the filter.
  get_repo_config(project)
      — resolve a project name through repos.yaml + forges.yaml to clone URLs
        and metadata. Cached with mtime-based invalidation.

Config files live at /etc/atc/repos.yaml and /etc/atc/forges.yaml inside the
container (bind-mounted from the host).
"""

from __future__ import annotations

import json
import logging
import threading
from pathlib import Path
from typing import Any

import asyncpg
import yaml
from mcp.server.fastmcp import FastMCP

from atc.context import require_caller

log = logging.getLogger("atc.tools.queue")


_REPOS_YAML_PATH = Path("/etc/atc/repos.yaml")
_FORGES_YAML_PATH = Path("/etc/atc/forges.yaml")

_VALID_WORKTREE_STATUS = frozenset({"active", "submitted", "merged", "abandoned"})


# ────────────────────────── helpers ──────────────────────────


def _extract_user_from_identity(identity: str) -> str:
    """director:workflow:tbarnes:01 → tbarnes.

    Falls back to 'default' for anything that doesn't match the 4-part
    role:project:user:instance convention.
    """
    parts = identity.split(":")
    return parts[-2] if len(parts) >= 4 else "default"


async def _close_queue_row_impl(
    pool: asyncpg.Pool,
    caller_identity: str,
    issue_ref: str,
    project: str | None = None,
    reason: str = "manual",
    final_status: str = "completed",
) -> dict[str, Any]:
    """Extracted so DB-backed tests can exercise the SQL + audit path
    without needing a FastMCP + bearer-auth harness."""
    if final_status not in ("completed", "cancelled"):
        raise ValueError(
            "final_status must be 'completed' or 'cancelled', "
            f"got {final_status!r}",
        )
    # Two arg shapes: UPDATE needs final_status as $1 + filter args;
    # SELECT disambiguation only needs the filter args (no final_status).
    select_args: list[Any] = [issue_ref]
    where = "issue_ref = $1"
    if project is not None:
        select_args.append(project)
        where += f" AND project = ${len(select_args)}"
    update_args: list[Any] = [final_status, issue_ref]
    update_where = "issue_ref = $2"
    if project is not None:
        update_args.append(project)
        update_where += f" AND project = ${len(update_args)}"

    async with pool.acquire() as conn:
        async with conn.transaction():
            rows = await conn.fetch(
                f"UPDATE issue_queue "
                f"   SET status = $1, updated_at = datetime_now() "
                f" WHERE {update_where} "
                f"   AND status IN ('queued', 'assigned') "
                f"RETURNING id, project, issue_ref, status",
                *update_args,
            )
            if not rows:
                existing = await conn.fetchrow(
                    f"SELECT id, status FROM issue_queue WHERE {where} "
                    f"LIMIT 1",
                    *select_args,
                )
                if existing is None:
                    raise ValueError(
                        f"no queue row for issue_ref {issue_ref!r}",
                    )
                raise ValueError(
                    f"issue {issue_ref!r} is not closable "
                    f"(current status={existing['status']!r})",
                )

            await conn.execute(
                "INSERT INTO audit_log (actor, action, target, detail, logged_at) "
                "VALUES ($1, 'close_queue_row', $2, $3::jsonb, datetime_now())",
                caller_identity, issue_ref,
                json.dumps({
                    "project": project,
                    "reason": reason,
                    "final_status": final_status,
                    "closed_ids": [r["id"] for r in rows],
                }),
            )

    return {
        "closed": [dict(r) for r in rows],
        "count": len(rows),
        "reason": reason,
    }


async def _reconcile_queue_impl(
    pool: asyncpg.Pool,
    caller_identity: str,
    issue_refs: list[str],
    project: str | None = None,
    reason: str = "commit_landed",
) -> dict[str, Any]:
    if not issue_refs:
        return {"closed": [], "skipped": [], "count": 0, "reason": reason}

    closed: list[dict[str, Any]] = []
    skipped: list[dict[str, Any]] = []
    async with pool.acquire() as conn:
        async with conn.transaction():
            for ref in issue_refs:
                args: list[Any] = [ref]
                where = "issue_ref = $1"
                if project is not None:
                    args.append(project)
                    where += f" AND project = ${len(args)}"

                row = await conn.fetchrow(
                    f"UPDATE issue_queue "
                    f"   SET status = 'completed', updated_at = datetime_now() "
                    f" WHERE {where} "
                    f"   AND status IN ('queued', 'assigned') "
                    f"RETURNING id, project, issue_ref, status",
                    *args,
                )
                if row is not None:
                    closed.append(dict(row))
                else:
                    existing_status = await conn.fetchval(
                        f"SELECT status FROM issue_queue WHERE {where} LIMIT 1",
                        *args,
                    )
                    skipped.append({
                        "issue_ref": ref,
                        "reason": (
                            "missing" if existing_status is None
                            else f"already_{existing_status}"
                        ),
                    })

            if closed:
                await conn.execute(
                    "INSERT INTO audit_log (actor, action, target, detail, logged_at) "
                    "VALUES ($1, 'reconcile_queue', $2, $3::jsonb, datetime_now())",
                    caller_identity, f"batch:{len(closed)}",
                    json.dumps({
                        "project": project,
                        "reason": reason,
                        "closed_refs": [r["issue_ref"] for r in closed],
                        "skipped_refs": [s["issue_ref"] for s in skipped],
                    }),
                )

    return {
        "closed": closed,
        "skipped": skipped,
        "count": len(closed),
        "reason": reason,
    }


class _ConfigCache:
    """Cache for repos.yaml and forges.yaml with mtime-based invalidation.

    Rereads the YAML only when the file's mtime changes; otherwise serves
    the in-memory copy. Thread-safe for the (rare) concurrent reload case —
    FastMCP runs tool handlers on the asyncio thread, but a single lock
    keeps us honest if that ever changes.
    """

    def __init__(
        self,
        repos_path: Path = _REPOS_YAML_PATH,
        forges_path: Path = _FORGES_YAML_PATH,
    ) -> None:
        self._repos_path = repos_path
        self._forges_path = forges_path
        self._repos_mtime: float | None = None
        self._forges_mtime: float | None = None
        self._repos_data: dict[str, Any] = {}
        self._forges_data: dict[str, Any] = {}
        self._lock = threading.Lock()

    def _load(self, path: Path) -> dict[str, Any]:
        try:
            with path.open("r", encoding="utf-8") as fh:
                data = yaml.safe_load(fh) or {}
        except FileNotFoundError as exc:
            raise ValueError(f"config file not found: {path}") from exc
        except yaml.YAMLError as exc:
            raise ValueError(f"failed to parse {path}: {exc}") from exc
        if not isinstance(data, dict):
            raise ValueError(f"{path} must parse to a mapping, got {type(data).__name__}")
        return data

    def load_repos(self) -> dict[str, Any]:
        with self._lock:
            try:
                mtime = self._repos_path.stat().st_mtime
            except FileNotFoundError as exc:
                raise ValueError(f"config file not found: {self._repos_path}") from exc
            if mtime != self._repos_mtime:
                self._repos_data = self._load(self._repos_path)
                self._repos_mtime = mtime
            return self._repos_data

    def load_forges(self) -> dict[str, Any]:
        with self._lock:
            try:
                mtime = self._forges_path.stat().st_mtime
            except FileNotFoundError as exc:
                raise ValueError(f"config file not found: {self._forges_path}") from exc
            if mtime != self._forges_mtime:
                self._forges_data = self._load(self._forges_path)
                self._forges_mtime = mtime
            return self._forges_data


def _build_ssh_clone_url(forge_entry: dict[str, Any], path: str, default_host: str) -> str:
    """Build an SSH clone URL honoring the forge's declared ssh_host/ssh_port/ssh_user.

    Uses scp-style (user@host:path.git) when ssh_port is 22 or unset — matches
    long-standing git convention and keeps GitHub-style forges compact. Uses
    the explicit ssh://user@host:port/path.git URI form whenever a non-default
    port is declared, because scp-style has no way to carry a port number.
    """
    host = forge_entry.get("ssh_host") or default_host
    user = forge_entry.get("ssh_user", "git")
    port = forge_entry.get("ssh_port")
    if port and int(port) != 22:
        return f"ssh://{user}@{host}:{port}/{path}.git"
    return f"{user}@{host}:{path}.git"


def _resolve_repo(
    cache: _ConfigCache,
    project: str,
) -> dict[str, Any]:
    """Resolve `project` → merged repo + forge config dict.

    Returned shape:
        {project, forge, forge_type, clone_url_ssh, clone_url_https,
         default_branch, priority}
    """
    repos_doc = cache.load_repos()
    forges_doc = cache.load_forges()

    repos = repos_doc.get("repos") or {}
    if project not in repos:
        raise ValueError(f"project {project!r} not found in repos.yaml")
    repo_entry = repos[project] or {}

    forge_name = repo_entry.get("forge") or repos_doc.get("default_forge")
    if not forge_name:
        raise ValueError(
            f"no forge configured for project {project!r} "
            f"(no per-repo forge and no default_forge)",
        )

    forges = forges_doc.get("forges") or {}
    if forge_name not in forges:
        raise ValueError(
            f"forge {forge_name!r} (for project {project!r}) not found in forges.yaml",
        )
    forge_entry = forges[forge_name] or {}
    forge_type = forge_entry.get("type")
    if forge_type not in ("gitea", "github"):
        raise ValueError(
            f"forge {forge_name!r} has unknown type {forge_type!r}; expected gitea|github",
        )

    path = repo_entry.get("path")
    if not path:
        raise ValueError(f"project {project!r} has no path in repos.yaml")

    # Clone URL conventions per the Phase 4 spec.
    if forge_name == "gitea-local":
        clone_url_ssh = _build_ssh_clone_url(forge_entry, path, default_host="192.168.0.135")
        clone_url_https = f"http://192.168.0.135:8418/{path}.git"
    elif forge_name == "github-minimumbuilds":
        clone_url_ssh = f"git@github.com:{path}.git"
        clone_url_https = f"https://github.com/{path}.git"
    else:
        # Generic fallback: derive from base_url if the forge declares one.
        base_url = forge_entry.get("base_url", "").rstrip("/")
        default_host = base_url.split("//")[-1].split("/")[0] if base_url else ""
        clone_url_ssh = _build_ssh_clone_url(forge_entry, path, default_host=default_host)
        clone_url_https = f"{base_url}/{path}.git" if base_url else ""

    default_branch = repo_entry.get("default_branch") or forge_entry.get(
        "default_branch", "main",
    )
    priority = repo_entry.get("priority", 50)
    infra_repo = bool(repo_entry.get("infra_repo", False))

    return {
        "project": project,
        "forge": forge_name,
        "forge_type": forge_type,
        "clone_url_ssh": clone_url_ssh,
        "clone_url_https": clone_url_https,
        "default_branch": default_branch,
        "priority": priority,
        "infra_repo": infra_repo,
    }


# Process-wide cache shared by `register_tools` and any other module that
# needs to read repos.yaml (e.g. `approvals.submit` consulting `infra_repo`).
_module_cache = _ConfigCache()


def is_infra_repo(project: str) -> bool:
    """Return True iff `project` is marked `infra_repo: true` in repos.yaml.

    Returns False if the project isn't listed, or if repos.yaml/forges.yaml
    can't be loaded — i.e. unknown projects fall back to the safe default
    (TE gate applies). Callers should treat a True result as a deliberate
    opt-in flag for orchestration/infra repos that don't fit the AIRL
    happy-path/sad-path test model.
    """
    try:
        return bool(_resolve_repo(_module_cache, project).get("infra_repo", False))
    except ValueError:
        return False


# ────────────────────────── register_tools ──────────────────────────


def register_tools(mcp: FastMCP, state: Any) -> None:
    """Attach Phase 4 tools to the FastMCP instance. `state` carries the pool."""

    cache = _module_cache

    # ────────────────────────── intake ──────────────────────────

    @mcp.tool()
    async def intake_issue(
        forge: str,
        forge_issue_number: int,
        forge_repo: str,
        forge_url: str,
        title: str,
        body: str,
        image_desc: str | None = None,
        creator_id: str = "default",
    ) -> dict[str, Any]:
        """Record (or refresh) a forge-issue row in gh_issues.

        Dedup is on (gh_issue_number, gh_repo) — on conflict, the existing
        row's title/body/image_desc/updated_at are refreshed and returned.
        `forge` tags the row so the poller can distinguish Gitea from GitHub
        later. Any authenticated caller may invoke this (the forge_poller
        background task calls it on the Director's behalf).
        """
        require_caller()
        if not forge:
            raise ValueError("forge must be non-empty")
        if forge_issue_number <= 0:
            raise ValueError(
                f"forge_issue_number must be positive, got {forge_issue_number}",
            )

        async with state.pool.acquire() as conn:
            row = await conn.fetchrow(
                """
                INSERT INTO gh_issues (
                    gh_issue_number, gh_repo, gh_url, title, body, image_desc,
                    forge, creator_id, workflow_stage, created_at, updated_at
                )
                VALUES ($1, $2, $3, $4, $5, $6, $7, $8,
                        'pending_triage', datetime_now(), datetime_now())
                ON CONFLICT (gh_issue_number, gh_repo) DO UPDATE SET
                    title       = EXCLUDED.title,
                    body        = EXCLUDED.body,
                    image_desc  = EXCLUDED.image_desc,
                    gh_url      = EXCLUDED.gh_url,
                    forge       = EXCLUDED.forge,
                    updated_at  = datetime_now()
                RETURNING id, gh_issue_number, gh_repo, gh_url, title, body,
                          image_desc, forge, workflow_stage, creator_id,
                          created_at, updated_at;
                """,
                forge_issue_number, forge_repo, forge_url, title, body,
                image_desc, forge, creator_id,
            )
        return dict(row)

    # ────────────────────────── dispatch ──────────────────────────

    @mcp.tool()
    async def dispatch_issue(
        project: str,
        issue_ref: str,
        title: str,
        priority: int = 50,
        arch_constraint: str | None = None,
        job_type: str = "implement",
    ) -> dict[str, Any]:
        """Director routes an issue into the dispatch queue.

        `creator_id` is derived from the calling Director's identity
        (role:project:user:instance → user). If repos.yaml declares a
        per-project `priority` override and the caller left `priority` at
        the default 50, that override wins; an explicit non-default value
        always wins. Fails cleanly if (issue_ref, project) already has a
        queue row.
        """
        caller = require_caller(role="director")
        creator_user = _extract_user_from_identity(caller.identity)

        # Per-repo priority override: only applies if the caller left the
        # default in place. Explicit non-default callers win.
        if priority == 50:
            try:
                resolved = _resolve_repo(cache, project)
                priority = int(resolved.get("priority", 50))
            except ValueError:
                # Config missing/bad — fall back to default 50 rather than
                # blocking dispatch. The YAMLs may legitimately be absent
                # in tests.
                log.debug(
                    "dispatch_issue: no repo config for %r, using priority=50",
                    project,
                )

        async with state.pool.acquire() as conn:
            try:
                row = await conn.fetchrow(
                    """
                    INSERT INTO issue_queue (
                        project, issue_ref, creator_id, title, priority,
                        status, arch_constraint, job_type,
                        created_at, updated_at
                    )
                    VALUES ($1, $2, $3, $4, $5, 'queued', $6, $7,
                            datetime_now(), datetime_now())
                    RETURNING id, project, issue_ref, creator_id, title,
                              priority, status, arch_constraint, job_type,
                              assigned_to, worker_user_id, created_at,
                              updated_at;
                    """,
                    project, issue_ref, creator_user, title, priority,
                    arch_constraint, job_type,
                )
            except asyncpg.UniqueViolationError as exc:
                existing = await conn.fetchrow(
                    """
                    SELECT id, project, issue_ref, creator_id, title,
                           priority, status, assigned_to, worker_user_id,
                           created_at
                      FROM issue_queue
                     WHERE issue_ref = $1 AND project = $2
                    """,
                    issue_ref, project,
                )
                existing_repr = dict(existing) if existing else None
                raise ValueError(
                    f"issue {issue_ref!r} in project {project!r} is already "
                    f"queued (existing={existing_repr!r})",
                ) from exc
        return dict(row)

    # ────────────────────────── claim ──────────────────────────

    @mcp.tool()
    async def claim_issue(
        issue_ref: str,
        worker_user_id: str | None = None,
    ) -> dict[str, Any]:
        """Supervisor atomically flips a queued row to 'assigned'.

        The caller's identity is written as `assigned_to`. If
        `worker_user_id` is omitted, the Supervisor's own user (extracted
        from identity) is used. Fails if no row is both present AND still
        in 'queued' state — race-safe because the status=queued filter is
        inside the UPDATE.
        """
        caller = require_caller(role="supervisor")
        resolved_worker_user = (
            worker_user_id or _extract_user_from_identity(caller.identity)
        )
        async with state.pool.acquire() as conn:
            row = await conn.fetchrow(
                """
                UPDATE issue_queue
                   SET status = 'assigned',
                       assigned_to = $2,
                       worker_user_id = $3,
                       updated_at = datetime_now()
                 WHERE issue_ref = $1 AND status = 'queued'
                RETURNING id, project, issue_ref, creator_id, worker_user_id,
                          title, priority, status, assigned_to,
                          arch_constraint, job_type, created_at, updated_at;
                """,
                issue_ref, caller.identity, resolved_worker_user,
            )
            if row is None:
                # Disambiguate: does the row exist at all?
                existing_status = await conn.fetchval(
                    "SELECT status FROM issue_queue WHERE issue_ref = $1 LIMIT 1",
                    issue_ref,
                )
                if existing_status is None:
                    raise ValueError(f"no queue row for issue_ref {issue_ref!r}")
                raise ValueError(
                    f"issue {issue_ref!r} is not claimable "
                    f"(current status={existing_status!r})",
                )
        return dict(row)

    # ────────────────────────── close_queue_row ──────────────────────────

    @mcp.tool()
    async def close_queue_row(
        issue_ref: str,
        project: str | None = None,
        reason: str = "manual",
        final_status: str = "completed",
    ) -> dict[str, Any]:
        """Director marks a queued/assigned issue row as done.

        Use this to reconcile queue rows whose commits already landed on
        main (for example, where the Worker/Supervisor merged out-of-band
        without going through `merge_approved`, which is the normal path
        that closes the row). `final_status` may be 'completed' or
        'cancelled'; 'completed' is the right choice when the work landed,
        'cancelled' when the issue is being abandoned.

        If `project` is omitted, matches by `issue_ref` alone — which is
        unique-ish but not strictly unique across projects. Pass `project`
        whenever you have it to avoid surprises.
        """
        caller = require_caller(role="director")
        return await _close_queue_row_impl(
            state.pool, caller.identity,
            issue_ref=issue_ref, project=project,
            reason=reason, final_status=final_status,
        )

    # ────────────────────────── reconcile_queue ──────────────────────────

    @mcp.tool()
    async def reconcile_queue(
        issue_refs: list[str],
        project: str | None = None,
        reason: str = "commit_landed",
    ) -> dict[str, Any]:
        """Bulk-close stale queued/assigned rows. Director-only.

        Designed for the reconciler flow: the caller (Director or an
        operator tool) has already confirmed — by inspecting git log on
        main — that each listed issue's commit has landed. We flip every
        matching row to 'completed' atomically and return a per-ref
        summary.

        Refs that don't have a queue row, or whose row is already
        terminal, are reported in the `skipped` list rather than raising —
        this tool is meant to be tolerant so a batch run doesn't abort
        on the first stale entry.
        """
        caller = require_caller(role="director")
        return await _reconcile_queue_impl(
            state.pool, caller.identity,
            issue_refs=issue_refs, project=project, reason=reason,
        )

    # ────────────────────────── queue query ──────────────────────────

    @mcp.tool()
    async def query_queue(
        status: str = "queued",
        project: str | None = None,
        limit: int = 100,
    ) -> dict[str, Any]:
        """Read the issue queue. `status='all'` drops the status filter.

        Rows are ordered highest-priority first (lower numbers = higher
        priority per v1 convention: AIRL=10, default=50), then oldest
        first to keep FIFO inside a priority band.
        """
        require_caller()
        if limit <= 0 or limit > 10_000:
            raise ValueError(f"limit must be in [1, 10000], got {limit}")

        clauses: list[str] = []
        args: list[Any] = []
        if status != "all":
            args.append(status)
            clauses.append(f"status = ${len(args)}")
        if project is not None:
            args.append(project)
            clauses.append(f"project = ${len(args)}")
        where_sql = f"WHERE {' AND '.join(clauses)}" if clauses else ""
        args.append(limit)
        sql = (
            "SELECT id, project, issue_ref, creator_id, worker_user_id, title, "
            "       priority, status, assigned_to, arch_constraint, job_type, "
            "       blocked_by, created_at, updated_at "
            "  FROM issue_queue "
            f" {where_sql} "
            f"ORDER BY priority ASC, created_at ASC LIMIT ${len(args)}"
        )
        async with state.pool.acquire() as conn:
            rows = await conn.fetch(sql, *args)
        return {"rows": [dict(r) for r in rows], "count": len(rows)}

    # ────────────────────────── supervisor ownership ──────────────────────────

    @mcp.tool()
    async def query_supervisor_ownership(project: str) -> dict[str, Any]:
        """Return `{owner, since}` — whoever currently holds the active
        Supervisor slot for `project`, or both null if the slot is open."""
        require_caller()
        async with state.pool.acquire() as conn:
            row = await conn.fetchrow(
                "SELECT identity, created_at FROM agents "
                "WHERE role='supervisor' AND project=$1 AND status='active' "
                "LIMIT 1",
                project,
            )
        if row is None:
            return {"owner": None, "since": None}
        return {"owner": row["identity"], "since": row["created_at"]}

    # ────────────────────────── sequences ──────────────────────────

    @mcp.tool()
    async def next_sequence(
        sequence_name: str,
        user_id: str = "default",
    ) -> dict[str, Any]:
        """Atomic counter for generated artifact IDs. Increments and
        returns the new value. Seeded sequences: SUB, ESC, REQ, APPROVE,
        SPEC, TE (see schema/004_seed.sql)."""
        require_caller()
        async with state.pool.acquire() as conn:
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
        return {
            "sequence_name": sequence_name,
            "user_id": user_id,
            "next_value": next_value,
        }

    # ────────────────────────── worktrees ──────────────────────────

    @mcp.tool()
    async def create_worktree(
        name: str,
        repo: str,
        issue_ref: str,
        worker_id: str,
    ) -> dict[str, Any]:
        """Register a worktree row. Caller must be a Supervisor (managing
        their Worker's tree) or the Worker itself (self-registration).

        Fails cleanly on duplicate (name, user_id='default')."""
        caller = require_caller()
        if caller.role not in ("supervisor", "worker"):
            raise PermissionError(
                f"role {caller.role!r} cannot create worktrees "
                f"(need supervisor or worker)",
            )
        if caller.role == "worker" and caller.identity != worker_id:
            raise PermissionError(
                f"worker {caller.identity!r} cannot register a worktree for "
                f"another worker {worker_id!r}",
            )

        async with state.pool.acquire() as conn:
            try:
                row = await conn.fetchrow(
                    """
                    INSERT INTO worktrees (name, user_id, repo, issue_ref,
                                           worker_id, status,
                                           created_at, updated_at)
                    VALUES ($1, 'default', $2, $3, $4, 'active',
                            datetime_now(), datetime_now())
                    RETURNING name, user_id, repo, issue_ref, worker_id,
                              status, created_at, updated_at;
                    """,
                    name, repo, issue_ref, worker_id,
                )
            except asyncpg.UniqueViolationError as exc:
                existing = await conn.fetchrow(
                    "SELECT name, repo, worker_id, status, created_at "
                    "FROM worktrees WHERE name = $1 AND user_id = 'default'",
                    name,
                )
                existing_repr = dict(existing) if existing else None
                raise ValueError(
                    f"worktree {name!r} already exists "
                    f"(existing={existing_repr!r})",
                ) from exc
        return dict(row)

    @mcp.tool()
    async def update_worktree_status(
        name: str,
        status: str,
    ) -> dict[str, Any]:
        """Move a worktree through its lifecycle. Valid status:
        active | submitted | merged | abandoned. Caller must be a
        Worker, Supervisor, or Merger."""
        caller = require_caller()
        if caller.role not in ("worker", "supervisor", "merger"):
            raise PermissionError(
                f"role {caller.role!r} cannot update worktree status "
                f"(need worker, supervisor, or merger)",
            )
        if status not in _VALID_WORKTREE_STATUS:
            raise ValueError(
                f"invalid status {status!r}; must be one of "
                f"{sorted(_VALID_WORKTREE_STATUS)}",
            )
        async with state.pool.acquire() as conn:
            row = await conn.fetchrow(
                """
                UPDATE worktrees
                   SET status = $2,
                       updated_at = datetime_now()
                 WHERE name = $1
                RETURNING name, user_id, repo, issue_ref, worker_id,
                          status, created_at, updated_at;
                """,
                name, status,
            )
            if row is None:
                raise ValueError(f"no worktree named {name!r}")
        return dict(row)

    @mcp.tool()
    async def query_worktrees(
        status: str = "active",
        project: str | None = None,
    ) -> dict[str, Any]:
        """List worktrees. `status='all'` drops the status filter.
        `project` filters on the `repo` column (v1 used repo≈project name)."""
        require_caller()
        clauses: list[str] = []
        args: list[Any] = []
        if status != "all":
            args.append(status)
            clauses.append(f"status = ${len(args)}")
        if project is not None:
            args.append(project)
            clauses.append(f"repo = ${len(args)}")
        where_sql = f"WHERE {' AND '.join(clauses)}" if clauses else ""
        sql = (
            "SELECT name, user_id, repo, issue_ref, worker_id, status, "
            "       created_at, updated_at "
            "  FROM worktrees "
            f" {where_sql} "
            "ORDER BY created_at DESC"
        )
        async with state.pool.acquire() as conn:
            rows = await conn.fetch(sql, *args)
        return {"rows": [dict(r) for r in rows], "count": len(rows)}

    # ────────────────────────── repo config ──────────────────────────

    @mcp.tool()
    async def get_repo_config(project: str) -> dict[str, Any]:
        """Resolve `project` through repos.yaml + forges.yaml.

        Returns {project, forge, forge_type, clone_url_ssh, clone_url_https,
        default_branch, priority}. Raises ValueError if the project isn't
        in repos.yaml or its forge isn't declared in forges.yaml. Any
        authenticated caller."""
        require_caller()
        return _resolve_repo(cache, project)
