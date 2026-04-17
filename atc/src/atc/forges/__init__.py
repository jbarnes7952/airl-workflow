"""Phase 7 — pluggable forge abstraction.

Subpackage provides:
  - ``Forge``          : ABC describing the forge surface (issues, MRs,
                         webhooks, clone URLs).
  - ``ForgeRegistry``  : loads /etc/atc/forges.yaml + /etc/atc/repos.yaml and
                         resolves a repo name to a (Forge, repo_path) pair.

Concrete implementations:
  - ``GiteaForge``     : full impl against Gitea REST API v1.
  - ``GitHubForge``    : stub (methods raise NotImplementedError) so the
                         registry can still instantiate GitHub-backed repos
                         until Phase 7.5 lands the real client.
"""

from __future__ import annotations

from atc.forges.base import (
    CommentRef,
    Forge,
    IssueRef,
    MrRef,
    NormalizedEvent,
    PipelineStatus,
)
from atc.forges.registry import ForgeRegistry

__all__ = [
    "CommentRef",
    "Forge",
    "ForgeRegistry",
    "IssueRef",
    "MrRef",
    "NormalizedEvent",
    "PipelineStatus",
]
