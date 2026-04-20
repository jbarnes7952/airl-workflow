"""Forge ABC + common return types.

The ``Forge`` ABC defines the surface every concrete forge implementation
must provide. Callers (registry, tools/forge.py) only ever depend on this
module — never on a concrete forge.

Return types are dataclasses with ``to_dict`` helpers rather than plain
dicts so the tool layer can rely on shapes but still serialise cleanly
over JSON-RPC.
"""

from __future__ import annotations

import abc
from dataclasses import asdict, dataclass, field
from typing import Any


@dataclass
class IssueRef:
    """A reference to a forge issue.

    ``number`` is the forge's native issue number (Gitea "index",
    GitHub "number"). ``url`` is the web URL for humans.
    """

    number: int
    title: str
    body: str
    state: str
    url: str
    author: str
    labels: list[str] = field(default_factory=list)
    created_at: str | None = None
    updated_at: str | None = None

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)


@dataclass
class CommentRef:
    """A reference to a forge comment (on an issue or MR)."""

    id: int
    body: str
    author: str
    url: str
    created_at: str | None = None

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)


@dataclass
class MrRef:
    """A reference to a merge/pull request."""

    number: int
    title: str
    state: str
    source_branch: str
    target_branch: str
    url: str
    author: str
    mergeable: bool | None = None

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)


@dataclass
class PipelineStatus:
    """Combined CI/commit-status for a ref.

    ``state`` is a normalised string — one of
    ``success``, ``pending``, ``failure``, ``error``, ``unknown``.
    ``statuses`` is the raw per-check breakdown.
    """

    ref: str
    state: str
    statuses: list[dict[str, Any]] = field(default_factory=list)
    url: str | None = None

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)


@dataclass
class NormalizedEvent:
    """Normalised webhook event shape.

    Concrete forges translate their native webhook payloads into this
    canonical form so the rest of ATC never sees Gitea-vs-GitHub skew.
    """

    forge: str
    event: str
    repo: str
    action: str
    user: str
    number: int | None = None
    title: str | None = None
    body: str | None = None
    raw: dict[str, Any] = field(default_factory=dict)

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)


class Forge(abc.ABC):
    """Abstract forge — issues, MRs, pipelines, webhooks, clone URLs.

    Concrete subclasses populate ``name`` (the config key, e.g.
    ``gitea-local``) and ``type`` (``gitea`` or ``github``) on instances.
    """

    name: str
    type: str

    @abc.abstractmethod
    async def list_open_issues(self, repo_path: str) -> list[IssueRef]: ...

    @abc.abstractmethod
    async def get_issue(self, repo_path: str, number: int) -> IssueRef: ...

    @abc.abstractmethod
    async def post_comment(
        self, repo_path: str, number: int, body: str,
    ) -> CommentRef: ...

    @abc.abstractmethod
    async def create_issue(
        self, repo_path: str, title: str, body: str,
    ) -> IssueRef: ...

    @abc.abstractmethod
    async def close_issue(
        self, repo_path: str, number: int, comment: str | None = None,
    ) -> None: ...

    @abc.abstractmethod
    async def open_mr(
        self,
        repo_path: str,
        source: str,
        target: str,
        title: str,
        body: str,
    ) -> MrRef: ...

    @abc.abstractmethod
    async def pipeline_status(
        self, repo_path: str, ref: str,
    ) -> PipelineStatus: ...

    @abc.abstractmethod
    def clone_url(self, repo_path: str, scheme: str = "ssh") -> str: ...

    @abc.abstractmethod
    def webhook_verify(
        self, headers: dict[str, str], raw_body: bytes,
    ) -> bool: ...

    @abc.abstractmethod
    def normalize_webhook(
        self, event_name: str, payload: dict[str, Any],
    ) -> NormalizedEvent | None: ...

    async def close(self) -> None:
        """Release any resources (e.g. shared httpx client). Default is a no-op."""
        return None
