"""Gitea REST API v1 implementation of the ``Forge`` ABC.

One ``GiteaForge`` instance per configured forge (keyed by config name
in the registry). The instance holds a single lazily-created
``httpx.AsyncClient`` so every tool call reuses connections.

Config (from forges.yaml):

    gitea-local:
      type: gitea
      base_url: http://127.0.0.1:8418
      api_path: /api/v1
      token_env: GITEA_TOKEN
      webhook_secret_env: GITEA_WEBHOOK_SECRET
"""

from __future__ import annotations

import hashlib
import hmac
import logging
import os
from typing import Any
from urllib.parse import urlparse

import httpx

from atc.forges.base import (
    CommentRef,
    Forge,
    IssueRef,
    MrRef,
    NormalizedEvent,
    PipelineStatus,
)

log = logging.getLogger("atc.forges.gitea")


# Gitea combined-status.state → normalised PipelineStatus.state.
# Gitea returns "pending", "success", "error", "failure" in the v1 API.
_GITEA_STATE_MAP = {
    "success": "success",
    "pending": "pending",
    "failure": "failure",
    "error": "error",
    "": "unknown",
}

# Events we care about. Anything else → normalize_webhook returns None.
_HANDLED_EVENTS = frozenset({"issues", "issue_comment", "pull_request", "push"})


class GiteaForge(Forge):
    """Forge implementation for a self-hosted Gitea instance."""

    type = "gitea"

    def __init__(
        self,
        name: str,
        base_url: str,
        api_path: str = "/api/v1",
        token_env: str = "GITEA_TOKEN",
        webhook_secret_env: str = "GITEA_WEBHOOK_SECRET",
        *,
        ssh_host: str | None = None,
        http_client: httpx.AsyncClient | None = None,
    ) -> None:
        self.name = name
        self._base_url = base_url.rstrip("/")
        self._api_path = "/" + api_path.strip("/")
        self._token_env = token_env
        self._webhook_secret_env = webhook_secret_env
        # Derive SSH host from base_url when not overridden. Gitea's SSH
        # service usually lives on the same host as HTTP.
        parsed = urlparse(self._base_url)
        self._ssh_host = ssh_host or parsed.hostname or "localhost"
        self._client: httpx.AsyncClient | None = http_client

    # ────────────────────────── internals ──────────────────────────

    def _token(self) -> str:
        tok = os.environ.get(self._token_env, "")
        if not tok:
            raise ValueError(
                f"gitea forge {self.name!r}: env var "
                f"{self._token_env!r} is unset/empty",
            )
        return tok

    def _webhook_secret(self) -> bytes:
        secret = os.environ.get(self._webhook_secret_env, "")
        if not secret:
            raise ValueError(
                f"gitea forge {self.name!r}: env var "
                f"{self._webhook_secret_env!r} is unset/empty",
            )
        return secret.encode("utf-8")

    def _api_url(self, path: str) -> str:
        return f"{self._base_url}{self._api_path}/{path.lstrip('/')}"

    def _headers(self) -> dict[str, str]:
        return {
            "Authorization": f"token {self._token()}",
            "Accept": "application/json",
            "Content-Type": "application/json",
        }

    async def _get_client(self) -> httpx.AsyncClient:
        if self._client is None:
            self._client = httpx.AsyncClient(timeout=30.0)
        return self._client

    async def close(self) -> None:
        if self._client is not None:
            await self._client.aclose()
            self._client = None

    @staticmethod
    def _issue_from_payload(data: dict[str, Any]) -> IssueRef:
        user = data.get("user") or {}
        return IssueRef(
            number=int(data.get("number") or data.get("index") or 0),
            title=data.get("title") or "",
            body=data.get("body") or "",
            state=data.get("state") or "open",
            url=data.get("html_url") or "",
            author=user.get("login") or user.get("username") or "",
            labels=[
                lbl.get("name", "")
                for lbl in (data.get("labels") or [])
                if isinstance(lbl, dict)
            ],
            created_at=data.get("created_at"),
            updated_at=data.get("updated_at"),
        )

    # ────────────────────────── issue ops ──────────────────────────

    async def list_open_issues(self, repo_path: str) -> list[IssueRef]:
        client = await self._get_client()
        r = await client.get(
            self._api_url(f"/repos/{repo_path}/issues"),
            params={"state": "open", "limit": 50, "type": "issues"},
            headers=self._headers(),
        )
        r.raise_for_status()
        rows = r.json() or []
        return [self._issue_from_payload(row) for row in rows]

    async def get_issue(self, repo_path: str, number: int) -> IssueRef:
        client = await self._get_client()
        r = await client.get(
            self._api_url(f"/repos/{repo_path}/issues/{number}"),
            headers=self._headers(),
        )
        r.raise_for_status()
        return self._issue_from_payload(r.json())

    async def post_comment(
        self, repo_path: str, number: int, body: str,
    ) -> CommentRef:
        client = await self._get_client()
        r = await client.post(
            self._api_url(f"/repos/{repo_path}/issues/{number}/comments"),
            json={"body": body},
            headers=self._headers(),
        )
        r.raise_for_status()
        data = r.json() or {}
        user = data.get("user") or {}
        return CommentRef(
            id=int(data.get("id") or 0),
            body=data.get("body") or "",
            author=user.get("login") or user.get("username") or "",
            url=data.get("html_url") or "",
            created_at=data.get("created_at"),
        )

    async def create_issue(
        self, repo_path: str, title: str, body: str,
    ) -> IssueRef:
        client = await self._get_client()
        r = await client.post(
            self._api_url(f"/repos/{repo_path}/issues"),
            json={"title": title, "body": body},
            headers=self._headers(),
        )
        r.raise_for_status()
        return self._issue_from_payload(r.json())

    async def close_issue(
        self, repo_path: str, number: int, comment: str | None = None,
    ) -> None:
        if comment:
            await self.post_comment(repo_path, number, comment)
        client = await self._get_client()
        r = await client.patch(
            self._api_url(f"/repos/{repo_path}/issues/{number}"),
            json={"state": "closed"},
            headers=self._headers(),
        )
        r.raise_for_status()

    # ────────────────────────── pull request ──────────────────────────

    async def open_mr(
        self,
        repo_path: str,
        source: str,
        target: str,
        title: str,
        body: str,
    ) -> MrRef:
        client = await self._get_client()
        r = await client.post(
            self._api_url(f"/repos/{repo_path}/pulls"),
            json={"title": title, "body": body, "head": source, "base": target},
            headers=self._headers(),
        )
        r.raise_for_status()
        data = r.json() or {}
        user = data.get("user") or {}
        head = data.get("head") or {}
        base = data.get("base") or {}
        return MrRef(
            number=int(data.get("number") or 0),
            title=data.get("title") or title,
            state=data.get("state") or "open",
            source_branch=head.get("ref") or source,
            target_branch=base.get("ref") or target,
            url=data.get("html_url") or "",
            author=user.get("login") or user.get("username") or "",
            mergeable=data.get("mergeable"),
        )

    # ────────────────────────── pipeline status ──────────────────────────

    async def pipeline_status(
        self, repo_path: str, ref: str,
    ) -> PipelineStatus:
        client = await self._get_client()
        r = await client.get(
            self._api_url(f"/repos/{repo_path}/commits/{ref}/status"),
            headers=self._headers(),
        )
        r.raise_for_status()
        data = r.json() or {}
        raw_state = (data.get("state") or data.get("status") or "").lower()
        norm_state = _GITEA_STATE_MAP.get(raw_state, "unknown")
        statuses = data.get("statuses") or []
        return PipelineStatus(
            ref=ref,
            state=norm_state,
            statuses=[s for s in statuses if isinstance(s, dict)],
            url=data.get("url") or data.get("commit_url"),
        )

    # ────────────────────────── clone URL ──────────────────────────

    def clone_url(self, repo_path: str, scheme: str = "ssh") -> str:
        if scheme == "ssh":
            return f"git@{self._ssh_host}:{repo_path}.git"
        if scheme == "https":
            return f"{self._base_url}/{repo_path}.git"
        raise ValueError(f"unknown clone scheme {scheme!r}; expected ssh|https")

    # ────────────────────────── webhook ──────────────────────────

    def webhook_verify(
        self, headers: dict[str, str], raw_body: bytes,
    ) -> bool:
        # Headers dict may be case-sensitive; normalise once.
        normalized = {k.lower(): v for k, v in headers.items()}
        provided = normalized.get("x-gitea-signature", "")
        if not provided:
            return False
        secret = self._webhook_secret()
        computed = hmac.new(secret, raw_body, hashlib.sha256).hexdigest()
        return hmac.compare_digest(computed, provided)

    def normalize_webhook(
        self, event_name: str, payload: dict[str, Any],
    ) -> NormalizedEvent | None:
        if event_name not in _HANDLED_EVENTS:
            return None

        repo = ""
        repo_obj = payload.get("repository") or {}
        if isinstance(repo_obj, dict):
            repo = repo_obj.get("full_name") or repo_obj.get("name") or ""

        sender = payload.get("sender") or {}
        user = (
            sender.get("login")
            or sender.get("username")
            or ""
        )

        action = payload.get("action") or ""
        number: int | None = None
        title: str | None = None
        body: str | None = None

        if event_name == "issues":
            issue = payload.get("issue") or {}
            number = issue.get("number") or issue.get("index")
            title = issue.get("title")
            body = issue.get("body")
        elif event_name == "issue_comment":
            issue = payload.get("issue") or {}
            comment = payload.get("comment") or {}
            number = issue.get("number") or issue.get("index")
            title = issue.get("title")
            body = comment.get("body")
        elif event_name == "pull_request":
            pr = payload.get("pull_request") or {}
            number = pr.get("number")
            title = pr.get("title")
            body = pr.get("body")
        elif event_name == "push":
            # push has no issue/pr number; action isn't sent by Gitea, but we
            # fill in something descriptive so callers don't see ''.
            action = action or "pushed"
            commits = payload.get("commits") or []
            if commits and isinstance(commits, list):
                first = commits[0] or {}
                if isinstance(first, dict):
                    title = first.get("message", "").splitlines()[0] or None

        return NormalizedEvent(
            forge=self.name,
            event=event_name,
            repo=repo,
            action=action,
            user=user,
            number=int(number) if number is not None else None,
            title=title,
            body=body,
            raw=payload,
        )
