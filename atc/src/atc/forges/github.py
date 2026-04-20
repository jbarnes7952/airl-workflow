"""GitHub forge stub.

Phase 7 ships the ABC and the Gitea implementation; the GitHub client is
deferred to Phase 7.5. This stub exists so:

  1. ``ForgeRegistry`` can instantiate a forge whose ``type == 'github'``
     without crashing at startup.
  2. The ABC surface is fully enumerated — changes to ``Forge`` break
     this module loudly (via abstract-method errors) the moment they land.

Every method raises ``NotImplementedError`` with the same deferral
message. Replace in Phase 7.5 with a PyGithub/httpx implementation.
"""

from __future__ import annotations

from typing import Any

from atc.forges.base import (
    CommentRef,
    Forge,
    IssueRef,
    MrRef,
    NormalizedEvent,
    PipelineStatus,
)

_DEFERRED = "GitHub forge impl deferred to Phase 7.5"


class GitHubForge(Forge):
    """GitHub forge — stub only. All methods raise NotImplementedError."""

    type = "github"

    def __init__(
        self,
        name: str,
        *,
        account: str | None = None,
        token_env: str = "GH_TOKEN",
        webhook_secret_env: str = "GITHUB_WEBHOOK_SECRET",
    ) -> None:
        self.name = name
        self._account = account
        self._token_env = token_env
        self._webhook_secret_env = webhook_secret_env

    async def list_open_issues(self, repo_path: str) -> list[IssueRef]:
        raise NotImplementedError(_DEFERRED)

    async def get_issue(self, repo_path: str, number: int) -> IssueRef:
        raise NotImplementedError(_DEFERRED)

    async def post_comment(
        self, repo_path: str, number: int, body: str,
    ) -> CommentRef:
        raise NotImplementedError(_DEFERRED)

    async def create_issue(
        self, repo_path: str, title: str, body: str,
    ) -> IssueRef:
        raise NotImplementedError(_DEFERRED)

    async def close_issue(
        self, repo_path: str, number: int, comment: str | None = None,
    ) -> None:
        raise NotImplementedError(_DEFERRED)

    async def open_mr(
        self,
        repo_path: str,
        source: str,
        target: str,
        title: str,
        body: str,
    ) -> MrRef:
        raise NotImplementedError(_DEFERRED)

    async def pipeline_status(
        self, repo_path: str, ref: str,
    ) -> PipelineStatus:
        raise NotImplementedError(_DEFERRED)

    def clone_url(self, repo_path: str, scheme: str = "ssh") -> str:
        raise NotImplementedError(_DEFERRED)

    def webhook_verify(
        self, headers: dict[str, str], raw_body: bytes,
    ) -> bool:
        raise NotImplementedError(_DEFERRED)

    def normalize_webhook(
        self, event_name: str, payload: dict[str, Any],
    ) -> NormalizedEvent | None:
        raise NotImplementedError(_DEFERRED)
