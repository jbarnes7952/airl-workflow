"""Unit tests for the repo-config resolver's SSH clone-URL construction.

Pure-Python; no DB or MCP transport required.
"""

from __future__ import annotations

from atc.tools.queue import _build_ssh_clone_url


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
