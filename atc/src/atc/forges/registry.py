"""ForgeRegistry — resolves repo names to forge instances via YAML config.

Reads two files:

  - forges.yaml: ``{forges: {NAME: {type, base_url, api_path, token_env,
                                     webhook_secret_env, ...}}}``
  - repos.yaml:  ``{default_forge, repos: {NAME: {path: org/name, forge?,
                                                   priority?}}}``

Maintains one concrete ``Forge`` instance per declared forge key, so
every repo mapped to the same forge shares an httpx client. The registry
reloads lazily when either YAML's mtime changes — old forge instances
are closed on reload so httpx connections don't leak.

Independent of ``atc.tools.queue._ConfigCache`` on purpose: the registry
instantiates long-lived forge objects, which the queue module has no
business owning. The two caches will sometimes both parse the same
YAMLs on a change; that cost is negligible.
"""

from __future__ import annotations

import asyncio
import logging
import threading
from pathlib import Path
from typing import Any

import yaml

from atc.forges.base import Forge
from atc.forges.gitea import GiteaForge
from atc.forges.github import GitHubForge

log = logging.getLogger("atc.forges.registry")


class ForgeRegistry:
    """Thread-safe registry of Forge instances keyed by config name."""

    def __init__(
        self,
        forges_yaml_path: str | Path,
        repos_yaml_path: str | Path,
    ) -> None:
        self._forges_path = Path(forges_yaml_path)
        self._repos_path = Path(repos_yaml_path)
        self._forges_mtime: float | None = None
        self._repos_mtime: float | None = None
        self._forges: dict[str, Forge] = {}
        self._repos: dict[str, dict[str, Any]] = {}
        self._default_forge: str | None = None
        self._lock = threading.Lock()

    # ────────────────────────── loading ──────────────────────────

    @staticmethod
    def _load_yaml(path: Path) -> dict[str, Any]:
        try:
            with path.open("r", encoding="utf-8") as fh:
                data = yaml.safe_load(fh) or {}
        except FileNotFoundError as exc:
            raise ValueError(f"config file not found: {path}") from exc
        except yaml.YAMLError as exc:
            raise ValueError(f"failed to parse {path}: {exc}") from exc
        if not isinstance(data, dict):
            raise ValueError(
                f"{path} must parse to a mapping, got {type(data).__name__}",
            )
        return data

    def _build_forge(self, name: str, cfg: dict[str, Any]) -> Forge:
        forge_type = cfg.get("type")
        if forge_type == "gitea":
            return GiteaForge(
                name=name,
                base_url=cfg.get("base_url", ""),
                api_path=cfg.get("api_path", "/api/v1"),
                token_env=cfg.get("token_env", "GITEA_TOKEN"),
                webhook_secret_env=cfg.get(
                    "webhook_secret_env", "GITEA_WEBHOOK_SECRET",
                ),
            )
        if forge_type == "github":
            return GitHubForge(
                name=name,
                account=cfg.get("account"),
                token_env=cfg.get("token_env", "GH_TOKEN"),
                webhook_secret_env=cfg.get(
                    "webhook_secret_env", "GITHUB_WEBHOOK_SECRET",
                ),
            )
        raise ValueError(
            f"forge {name!r} has unknown type {forge_type!r}; expected gitea|github",
        )

    def _reload_if_stale(self) -> None:
        """Reload both YAMLs if either's mtime has changed. Lock held by caller."""
        try:
            forges_mtime = self._forges_path.stat().st_mtime
            repos_mtime = self._repos_path.stat().st_mtime
        except FileNotFoundError as exc:
            raise ValueError(f"forge config missing: {exc}") from exc

        if (
            forges_mtime == self._forges_mtime
            and repos_mtime == self._repos_mtime
            and self._forges  # first call always falls through
        ):
            return

        forges_doc = self._load_yaml(self._forges_path)
        repos_doc = self._load_yaml(self._repos_path)

        forges_cfg = forges_doc.get("forges") or {}
        if not isinstance(forges_cfg, dict):
            raise ValueError("forges.yaml `forges` must be a mapping")
        repos_cfg = repos_doc.get("repos") or {}
        if not isinstance(repos_cfg, dict):
            raise ValueError("repos.yaml `repos` must be a mapping")

        # Schedule old forges to close asynchronously — we drop the
        # references regardless, so a failure closing them just leaks a
        # client. That's preferable to blocking a reload.
        stale = list(self._forges.values())
        new_forges: dict[str, Forge] = {}
        for name, cfg in forges_cfg.items():
            if not isinstance(cfg, dict):
                raise ValueError(f"forges.{name} must be a mapping")
            new_forges[name] = self._build_forge(name, cfg)

        self._forges = new_forges
        self._repos = {k: (v or {}) for k, v in repos_cfg.items()}
        self._default_forge = repos_doc.get("default_forge")
        self._forges_mtime = forges_mtime
        self._repos_mtime = repos_mtime

        if stale:
            _schedule_close(stale)
        log.info(
            "ForgeRegistry reloaded: %d forge(s), %d repo(s), default=%r",
            len(self._forges), len(self._repos), self._default_forge,
        )

    # ────────────────────────── public API ──────────────────────────

    def forge_for_repo(self, repo_name: str) -> tuple[Forge, str]:
        """Resolve a repo key to ``(forge_instance, org/repo_path)``."""
        with self._lock:
            self._reload_if_stale()
            if repo_name not in self._repos:
                raise ValueError(f"repo {repo_name!r} not found in repos.yaml")
            repo_entry = self._repos[repo_name]
            forge_name = repo_entry.get("forge") or self._default_forge
            if not forge_name:
                raise ValueError(
                    f"no forge for repo {repo_name!r} "
                    f"(no per-repo forge and no default_forge)",
                )
            if forge_name not in self._forges:
                raise ValueError(
                    f"forge {forge_name!r} (for repo {repo_name!r}) "
                    f"not found in forges.yaml",
                )
            path = repo_entry.get("path")
            if not path:
                raise ValueError(f"repo {repo_name!r} has no path in repos.yaml")
            return self._forges[forge_name], path

    def all_forges(self) -> dict[str, Forge]:
        """Return a copy of the name→Forge mapping."""
        with self._lock:
            self._reload_if_stale()
            return dict(self._forges)

    def repo_names(self) -> list[str]:
        """Return the list of repo keys from repos.yaml."""
        with self._lock:
            self._reload_if_stale()
            return list(self._repos.keys())

    def repo_entry(self, repo_name: str) -> dict[str, Any]:
        """Return the raw repos.yaml entry for ``repo_name`` (shallow copy)."""
        with self._lock:
            self._reload_if_stale()
            if repo_name not in self._repos:
                raise ValueError(f"repo {repo_name!r} not found in repos.yaml")
            return dict(self._repos[repo_name])

    async def close_all(self) -> None:
        """Close every underlying httpx client. Idempotent."""
        with self._lock:
            forges = list(self._forges.values())
            self._forges = {}
            self._forges_mtime = None
            self._repos_mtime = None
        for f in forges:
            try:
                await f.close()
            except Exception:
                log.exception("error closing forge %r", getattr(f, "name", "?"))


def _schedule_close(forges: list[Forge]) -> None:
    """Close a list of stale forges on the running loop, if any.

    Called during reload; we don't await because the caller may hold a
    non-async lock. If no loop is running (e.g. sync tests), we log and
    skip — a leaked idle httpx client is harmless enough for config
    reloads.
    """
    try:
        loop = asyncio.get_running_loop()
    except RuntimeError:
        log.debug("no running loop; skipping close of %d stale forge(s)", len(forges))
        return

    async def _closer() -> None:
        for f in forges:
            try:
                await f.close()
            except Exception:
                log.exception(
                    "error closing stale forge %r", getattr(f, "name", "?"),
                )

    loop.create_task(_closer())
