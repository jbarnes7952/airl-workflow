"""Phase 7 — forge-abstracted tools.

Thin MCP wrapper over ``atc.forges.ForgeRegistry``. Each tool resolves a
repo name to (forge, repo_path) and delegates to the forge instance, so
the tool code never sees a Gitea-vs-GitHub split.

Tools:
  list_issues(repo, state='open')        — any authenticated caller.
  get_issue(repo, number)                — any authenticated caller.
  post_comment(repo, number, body)       — director|supervisor|approver|merger.
  close_issue(repo, number, comment?)    — director|supervisor|merger.
  open_mr(repo, source, target, title, body)
                                         — supervisor|merger.
  pipeline_status(repo, ref)             — any authenticated caller.
  list_forge_repos()                     — any authenticated caller.

Auth is enforced via ``require_caller`` on the per-request identity.
Upstream httpx errors are not swallowed — the MCP client surfaces them.
"""

from __future__ import annotations

import logging
from typing import Any

from mcp.server.fastmcp import FastMCP

from atc.context import require_caller
from atc.forges.registry import ForgeRegistry

log = logging.getLogger("atc.tools.forge")

_FORGES_YAML_PATH = "/etc/atc/forges.yaml"
_REPOS_YAML_PATH = "/etc/atc/repos.yaml"


# Module-level registry singleton — built lazily on first tool call so
# import-time failures in forges.yaml don't blow up server startup.
_registry: ForgeRegistry | None = None


def _get_registry() -> ForgeRegistry:
    global _registry
    if _registry is None:
        _registry = ForgeRegistry(_FORGES_YAML_PATH, _REPOS_YAML_PATH)
    return _registry


def _require_role_in(allowed: set[str]) -> Any:
    """Auth helper — caller's role must be in ``allowed``. Returns TokenRecord."""
    caller = require_caller()
    if caller.role not in allowed:
        raise PermissionError(
            f"this tool requires one of {sorted(allowed)!r}, "
            f"caller is {caller.role!r}",
        )
    return caller


def register_tools(mcp: FastMCP, state: Any) -> None:
    """Attach Phase 7 tools."""

    # ────────────────────────── reads ──────────────────────────

    @mcp.tool()
    async def list_issues(
        repo: str,
        state: str = "open",
    ) -> dict[str, Any]:
        """List issues for ``repo``. Currently only ``state='open'`` is
        honoured across all forges — other values raise ValueError until
        the ABC grows a richer filter."""
        require_caller()
        log.info("list_issues repo=%r state=%r", repo, state)
        if state != "open":
            raise ValueError(
                f"state={state!r} not yet supported; only 'open' is implemented",
            )
        forge, repo_path = _get_registry().forge_for_repo(repo)
        issues = await forge.list_open_issues(repo_path)
        return {
            "repo": repo,
            "repo_path": repo_path,
            "forge": forge.name,
            "issues": [i.to_dict() for i in issues],
            "count": len(issues),
        }

    @mcp.tool()
    async def get_issue(repo: str, number: int) -> dict[str, Any]:
        """Fetch a single issue by forge-native number."""
        require_caller()
        log.info("get_issue repo=%r number=%d", repo, number)
        if number <= 0:
            raise ValueError(f"number must be positive, got {number}")
        forge, repo_path = _get_registry().forge_for_repo(repo)
        issue = await forge.get_issue(repo_path, number)
        return {
            "repo": repo,
            "repo_path": repo_path,
            "forge": forge.name,
            "issue": issue.to_dict(),
        }

    @mcp.tool()
    async def pipeline_status(repo: str, ref: str) -> dict[str, Any]:
        """Combined CI/commit-status for ``ref`` (branch, tag, or SHA)."""
        require_caller()
        log.info("pipeline_status repo=%r ref=%r", repo, ref)
        if not ref:
            raise ValueError("ref must be non-empty")
        forge, repo_path = _get_registry().forge_for_repo(repo)
        status = await forge.pipeline_status(repo_path, ref)
        return {
            "repo": repo,
            "repo_path": repo_path,
            "forge": forge.name,
            "status": status.to_dict(),
        }

    @mcp.tool()
    async def list_forge_repos() -> dict[str, Any]:
        """Return all configured repos with their forge mapping.

        Shape: ``{repos: [{name, path, forge, forge_type}, ...]}``."""
        require_caller()
        log.info("list_forge_repos")
        reg = _get_registry()
        out: list[dict[str, Any]] = []
        for name in reg.repo_names():
            try:
                forge, path = reg.forge_for_repo(name)
            except ValueError as exc:
                # Keep the row visible but mark it as unresolved so the
                # caller can act on misconfiguration.
                out.append(
                    {
                        "name": name,
                        "path": None,
                        "forge": None,
                        "forge_type": None,
                        "error": str(exc),
                    },
                )
                continue
            out.append(
                {
                    "name": name,
                    "path": path,
                    "forge": forge.name,
                    "forge_type": forge.type,
                },
            )
        return {"repos": out, "count": len(out)}

    # ────────────────────────── writes ──────────────────────────

    @mcp.tool()
    async def post_comment(
        repo: str,
        number: int,
        body: str,
    ) -> dict[str, Any]:
        """Post a comment on an issue. Roles: director, supervisor,
        approver, merger."""
        _require_role_in({"director", "supervisor", "approver", "merger"})
        # Redact body in the log (size only) — comments can be long.
        log.info(
            "post_comment repo=%r number=%d body_len=%d",
            repo, number, len(body),
        )
        if number <= 0:
            raise ValueError(f"number must be positive, got {number}")
        if not body.strip():
            raise ValueError("body must be non-empty")
        forge, repo_path = _get_registry().forge_for_repo(repo)
        comment = await forge.post_comment(repo_path, number, body)
        return {
            "repo": repo,
            "repo_path": repo_path,
            "forge": forge.name,
            "comment": comment.to_dict(),
        }

    @mcp.tool()
    async def close_issue(
        repo: str,
        number: int,
        comment: str | None = None,
    ) -> dict[str, Any]:
        """Close an issue, optionally posting ``comment`` first. Roles:
        director, supervisor, merger."""
        _require_role_in({"director", "supervisor", "merger"})
        log.info(
            "close_issue repo=%r number=%d with_comment=%s",
            repo, number, bool(comment),
        )
        if number <= 0:
            raise ValueError(f"number must be positive, got {number}")
        forge, repo_path = _get_registry().forge_for_repo(repo)
        await forge.close_issue(repo_path, number, comment)
        return {
            "repo": repo,
            "repo_path": repo_path,
            "forge": forge.name,
            "number": number,
            "state": "closed",
        }

    @mcp.tool()
    async def open_mr(
        repo: str,
        source: str,
        target: str,
        title: str,
        body: str,
    ) -> dict[str, Any]:
        """Open a merge/pull request. Roles: supervisor, merger."""
        _require_role_in({"supervisor", "merger"})
        log.info(
            "open_mr repo=%r source=%r target=%r title=%r",
            repo, source, target, title,
        )
        if not source or not target:
            raise ValueError("source and target must be non-empty")
        if not title.strip():
            raise ValueError("title must be non-empty")
        forge_inst, repo_path = _get_registry().forge_for_repo(repo)
        mr = await forge_inst.open_mr(repo_path, source, target, title, body)
        return {
            "repo": repo,
            "repo_path": repo_path,
            "forge": forge_inst.name,
            "mr": mr.to_dict(),
        }

    @mcp.tool()
    async def create_and_dispatch(
        repo: str,
        title: str,
        body: str,
        priority: int = 50,
        job_type: str = "implement",
    ) -> dict[str, Any]:
        """Overseer creates a Gitea issue and dispatches it to the work queue
        in one atomic step. The issue is accepted automatically — no Director
        review required. Roles: overseer.

        Returns the forge issue details and the queue row.
        """
        caller = _require_role_in({"overseer"})
        if not title.strip():
            raise ValueError("title must be non-empty")
        if not body.strip():
            raise ValueError("body must be non-empty")

        forge_inst, repo_path = _get_registry().forge_for_repo(repo)
        log.info(
            "create_and_dispatch repo=%r title=%r caller=%s",
            repo, title, caller.identity,
        )

        # Step 1 — create the issue on the forge.
        issue = await forge_inst.create_issue(repo_path, title, body)
        issue_ref = f"{repo}-{issue.number}"

        # Step 2 — insert into issue_queue (bypasses Director role gate).
        async with state.pool.acquire() as conn:
            row = await conn.fetchrow(
                """
                INSERT INTO issue_queue (
                    project, issue_ref, creator_id, title, priority,
                    status, job_type, created_at, updated_at
                )
                VALUES ($1, $2, $3, $4, $5, 'queued', $6,
                        datetime_now(), datetime_now())
                RETURNING id, project, issue_ref, creator_id, title,
                          priority, status, job_type, created_at, updated_at;
                """,
                repo, issue_ref, caller.identity, title, priority, job_type,
            )

        log.info(
            "create_and_dispatch queued issue_ref=%r queue_id=%d forge_number=%d",
            issue_ref, row["id"], issue.number,
        )
        return {
            "repo": repo,
            "forge": forge_inst.name,
            "issue": issue.to_dict(),
            "issue_ref": issue_ref,
            "queue": dict(row),
        }
