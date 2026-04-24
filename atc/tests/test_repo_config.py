"""Unit tests for the repo-config resolver's SSH clone-URL construction.

Pure-Python; no DB or MCP transport required.
"""

from __future__ import annotations

from pathlib import Path

import pytest
import yaml

from atc.tools.queue import (
    _build_ssh_clone_url,
    _ConfigCache,
    _resolve_repo,
)


def test_scp_style_when_port_unset():
    assert _build_ssh_clone_url({}, "MinimumBuilds/AIRL", default_host="github.com") == (
        "git@github.com:MinimumBuilds/AIRL.git"
    )


def test_scp_style_when_port_is_22():
    forge = {"ssh_host": "example.com", "ssh_port": 22}
    assert _build_ssh_clone_url(forge, "Org/Repo", default_host="ignored") == (
        "git@example.com:Org/Repo.git"
    )


def test_uri_form_when_port_nondefault():
    forge = {"ssh_host": "192.168.0.135", "ssh_port": 2222, "ssh_user": "git"}
    assert _build_ssh_clone_url(forge, "MinimumBuilds/AirTraffic", default_host="ignored") == (
        "ssh://git@192.168.0.135:2222/MinimumBuilds/AirTraffic.git"
    )


def test_uri_form_respects_custom_user():
    forge = {"ssh_host": "host.tld", "ssh_port": 2222, "ssh_user": "gitea"}
    assert _build_ssh_clone_url(forge, "o/r", default_host="") == (
        "ssh://gitea@host.tld:2222/o/r.git"
    )


def test_default_host_applied_when_forge_omits_ssh_host():
    forge = {"ssh_port": 2222}
    assert _build_ssh_clone_url(forge, "o/r", default_host="fallback.host") == (
        "ssh://git@fallback.host:2222/o/r.git"
    )


def test_string_port_accepted():
    forge = {"ssh_host": "h", "ssh_port": "2222"}
    assert _build_ssh_clone_url(forge, "o/r", default_host="") == (
        "ssh://git@h:2222/o/r.git"
    )


# ─────────────── infra_repo flag (airl-workflow-35) ───────────────


@pytest.fixture
def yaml_cache(tmp_path: Path):
    """Build a `_ConfigCache` reading from a tmp pair of yaml files."""
    forges = tmp_path / "forges.yaml"
    forges.write_text(yaml.safe_dump({
        "forges": {
            "gitea-local": {"type": "gitea", "ssh_host": "g.local"},
        },
    }))

    def make_cache(repos_doc: dict) -> _ConfigCache:
        repos_path = tmp_path / "repos.yaml"
        repos_path.write_text(yaml.safe_dump(repos_doc))
        return _ConfigCache(repos_path=repos_path, forges_path=forges)

    return make_cache


def test_resolve_repo_default_infra_repo_false(yaml_cache):
    cache = yaml_cache({
        "default_forge": "gitea-local",
        "repos": {
            "AIRL": {"path": "MinimumBuilds/AIRL"},
        },
    })
    resolved = _resolve_repo(cache, "AIRL")
    assert resolved["infra_repo"] is False


def test_resolve_repo_explicit_infra_repo_true(yaml_cache):
    cache = yaml_cache({
        "default_forge": "gitea-local",
        "repos": {
            "airl-workflow": {
                "path": "MinimumBuilds/airl-workflow",
                "infra_repo": True,
            },
        },
    })
    resolved = _resolve_repo(cache, "airl-workflow")
    assert resolved["infra_repo"] is True


def test_resolve_repo_explicit_infra_repo_false(yaml_cache):
    cache = yaml_cache({
        "default_forge": "gitea-local",
        "repos": {
            "AIRL": {"path": "MinimumBuilds/AIRL", "infra_repo": False},
        },
    })
    resolved = _resolve_repo(cache, "AIRL")
    assert resolved["infra_repo"] is False


def test_shipped_repos_yaml_marks_airl_workflow_as_infra():
    """The repos.yaml shipped with the repo must mark airl-workflow as infra.

    Guards against regressions where a repos.yaml edit drops the flag and
    re-introduces the airl-workflow-32 TE-gate failure mode.
    """
    repos_yaml = (
        Path(__file__).resolve().parents[2]
        / "atc" / "config" / "repos.yaml"
    )
    doc = yaml.safe_load(repos_yaml.read_text())
    entry = doc["repos"].get("airl-workflow")
    assert entry is not None, "airl-workflow missing from repos.yaml"
    assert entry.get("infra_repo") is True
