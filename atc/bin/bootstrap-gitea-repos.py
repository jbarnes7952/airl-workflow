#!/usr/bin/env python3
"""bootstrap-gitea-repos.py — one-shot mirror of MinimumBuilds ecosystem to local Gitea.

When to run:
    Once, during the migration from GitHub to the local Gitea instance on the
    NAS (192.168.0.135:8418). Re-running is safe: all operations are
    idempotent (create-if-missing for repos and webhooks, `git push --mirror`
    for refs).

Where to run:
    On the host that has local clones of every ecosystem repo under a shared
    root (default: /Users/tbarnes/repos). Initially this is the Mac; once
    the mirror is established the NAS itself can run it, but then local
    clones must exist there too. The script reads `<source-root>/<repo>`
    for each entry in repos.yaml.

What it does (per repo):
    1. Skip if the repo is pinned to a non-`gitea-local` forge.
    2. Warn + skip if no local clone exists.
    3. GET /repos/MinimumBuilds/<name> to detect existence.
    4. POST /orgs/MinimumBuilds/repos to create (private, default_branch=main,
       description from README first line).
    5. Add a `gitea` remote if absent, then `git push --mirror gitea`.
    6. Optionally register a shared webhook (--webhook-url).
    7. Verify refs match between origin and gitea (log-only).

Exit codes:
    0 — all repos handled (some may have been skipped cleanly).
    1 — at least one repo hit an unexpected error (push failed, API 5xx,
        webhook create failed, etc.). A summary is printed either way.
"""

from __future__ import annotations

import argparse
import logging
import os
import subprocess
import sys
from pathlib import Path
from typing import Any

import httpx
import yaml

LOG = logging.getLogger("bootstrap-gitea")

# Status tokens used in the summary table.
ST_CREATED = "created"
ST_EXISTS = "already-existed"
ST_LOCAL_MISSING = "local-missing"
ST_PUSH_FAILED = "push-failed"
ST_PUSH_OK = "pushed"
ST_WEBHOOK_ADDED = "webhook-added"
ST_WEBHOOK_EXISTS = "webhook-existed"
ST_WEBHOOK_FAILED = "webhook-failed"
ST_SKIP_FORGE = "skip-non-gitea-forge"
ST_DRY_RUN = "dry-run"
ST_API_ERROR = "api-error"


# --------------------------------------------------------------------------- #
# Config loading
# --------------------------------------------------------------------------- #


def load_yaml(path: Path) -> dict[str, Any]:
    with path.open() as f:
        data = yaml.safe_load(f)
    if not isinstance(data, dict):
        raise SystemExit(f"{path}: expected top-level mapping, got {type(data).__name__}")
    return data


def resolve_forge(repos_yaml: dict[str, Any], repo_name: str) -> str:
    default = repos_yaml.get("default_forge", "gitea-local")
    entry = repos_yaml.get("repos", {}).get(repo_name, {}) or {}
    return entry.get("forge", default)


def resolve_path(repos_yaml: dict[str, Any], repo_name: str) -> str:
    entry = repos_yaml.get("repos", {}).get(repo_name, {}) or {}
    return entry.get("path", f"MinimumBuilds/{repo_name}")


def load_forge(forges_yaml: dict[str, Any], forge_name: str) -> dict[str, Any]:
    forges = forges_yaml.get("forges", {})
    if forge_name not in forges:
        raise SystemExit(f"forge {forge_name!r} not declared in forges.yaml")
    return forges[forge_name]


# --------------------------------------------------------------------------- #
# Gitea client + API helpers
# --------------------------------------------------------------------------- #


def gitea_client(token: str, base_url: str, api_path: str) -> httpx.Client:
    base = base_url.rstrip("/") + api_path
    headers = {
        "Authorization": f"token {token}",
        "Accept": "application/json",
        "Content-Type": "application/json",
    }
    return httpx.Client(base_url=base, headers=headers, timeout=30.0)


def get_repo(client: httpx.Client, org: str, name: str) -> httpx.Response:
    return client.get(f"/repos/{org}/{name}")


def create_repo(
    client: httpx.Client,
    org: str,
    name: str,
    *,
    description: str,
) -> httpx.Response:
    body = {
        "name": name,
        "private": True,
        "default_branch": "main",
        "description": description or "",
        "auto_init": False,
    }
    return client.post(f"/orgs/{org}/repos", json=body)


def list_hooks(client: httpx.Client, org: str, name: str) -> list[dict[str, Any]]:
    r = client.get(f"/repos/{org}/{name}/hooks")
    r.raise_for_status()
    return r.json() or []


def create_hook(
    client: httpx.Client,
    org: str,
    name: str,
    *,
    webhook_url: str,
    secret: str,
) -> httpx.Response:
    body = {
        "type": "gitea",
        "active": True,
        "events": ["issues", "issue_comment", "pull_request", "push"],
        "config": {
            "url": webhook_url,
            "content_type": "json",
            "secret": secret,
        },
    }
    return client.post(f"/repos/{org}/{name}/hooks", json=body)


# --------------------------------------------------------------------------- #
# Local git helpers
# --------------------------------------------------------------------------- #


def run_git(
    args: list[str],
    *,
    cwd: Path,
    check: bool = True,
) -> subprocess.CompletedProcess[str]:
    LOG.debug("git %s  (cwd=%s)", " ".join(args), cwd)
    return subprocess.run(
        ["git", *args],
        cwd=str(cwd),
        check=check,
        capture_output=True,
        text=True,
    )


def read_description(local_path: Path) -> str:
    readme = local_path / "README.md"
    if not readme.exists():
        return ""
    try:
        with readme.open() as f:
            for raw in f:
                line = raw.strip().lstrip("#").strip()
                if line:
                    # Gitea caps descriptions; keep it short.
                    return line[:255]
    except OSError as exc:
        LOG.debug("could not read %s: %s", readme, exc)
    return ""


def ensure_remote(local_path: Path, remote_name: str, remote_url: str, *, dry_run: bool) -> None:
    result = run_git(["remote", "get-url", remote_name], cwd=local_path, check=False)
    if result.returncode == 0:
        existing = result.stdout.strip()
        if existing == remote_url:
            LOG.debug("remote %s already set to %s", remote_name, remote_url)
            return
        LOG.info(
            "remote %s points at %s; updating to %s",
            remote_name,
            existing,
            remote_url,
        )
        if dry_run:
            return
        run_git(["remote", "set-url", remote_name, remote_url], cwd=local_path)
        return
    LOG.info("adding remote %s -> %s", remote_name, remote_url)
    if dry_run:
        return
    run_git(["remote", "add", remote_name, remote_url], cwd=local_path)


def push_mirror(local_path: Path, remote_name: str, *, dry_run: bool) -> tuple[bool, str]:
    if dry_run:
        return True, "dry-run: would `git push --mirror`"
    result = run_git(
        ["push", "--mirror", remote_name],
        cwd=local_path,
        check=False,
    )
    if result.returncode == 0:
        return True, (result.stderr or result.stdout).strip()
    return False, (result.stderr or result.stdout).strip()


def ls_remote_refs(local_path: Path, remote: str) -> dict[str, str] | None:
    result = run_git(["ls-remote", remote], cwd=local_path, check=False)
    if result.returncode != 0:
        LOG.debug("ls-remote %s failed: %s", remote, result.stderr.strip())
        return None
    refs: dict[str, str] = {}
    for line in result.stdout.splitlines():
        parts = line.split()
        if len(parts) == 2:
            refs[parts[1]] = parts[0]
    return refs


def verify_refs(local_path: Path) -> str:
    """Compare origin vs gitea refs. Returns a status blurb for logging only."""
    origin = ls_remote_refs(local_path, "origin")
    gitea = ls_remote_refs(local_path, "gitea")
    if origin is None and gitea is None:
        return "refs: neither remote reachable"
    if origin is None:
        return f"refs: origin unreachable; gitea has {len(gitea or {})} refs"
    if gitea is None:
        return "refs: gitea unreachable"
    missing = set(origin) - set(gitea)
    extra = set(gitea) - set(origin)
    mismatched = {r for r in origin.keys() & gitea.keys() if origin[r] != gitea[r]}
    if not (missing or extra or mismatched):
        return f"refs: parity OK ({len(origin)} refs)"
    return (
        f"refs: diff — missing={len(missing)} extra={len(extra)} "
        f"mismatched={len(mismatched)}"
    )


# --------------------------------------------------------------------------- #
# Per-repo workflow
# --------------------------------------------------------------------------- #


def ensure_repo_exists(
    client: httpx.Client,
    org: str,
    name: str,
    *,
    description: str,
    dry_run: bool,
) -> tuple[str, str | None]:
    """Return (status, error-or-none). Status in {created, exists, api-error}."""
    r = get_repo(client, org, name)
    if r.status_code == 200:
        return ST_EXISTS, None
    if r.status_code != 404:
        return ST_API_ERROR, f"GET /repos/{org}/{name} -> {r.status_code}: {r.text[:200]}"

    if dry_run:
        LOG.info("[dry-run] would POST /orgs/%s/repos name=%s", org, name)
        return ST_CREATED, None

    rc = create_repo(client, org, name, description=description)
    if rc.status_code in (200, 201):
        return ST_CREATED, None
    return ST_API_ERROR, f"POST /orgs/{org}/repos -> {rc.status_code}: {rc.text[:300]}"


def ensure_webhook(
    client: httpx.Client,
    org: str,
    name: str,
    *,
    webhook_url: str,
    secret: str,
    dry_run: bool,
) -> tuple[str, str | None]:
    try:
        hooks = list_hooks(client, org, name)
    except httpx.HTTPStatusError as exc:
        return ST_WEBHOOK_FAILED, f"list hooks: {exc}"
    except httpx.HTTPError as exc:
        return ST_WEBHOOK_FAILED, f"list hooks: {exc}"

    for hook in hooks:
        cfg = hook.get("config") or {}
        if cfg.get("url") == webhook_url:
            return ST_WEBHOOK_EXISTS, None

    if dry_run:
        LOG.info("[dry-run] would POST webhook url=%s on %s/%s", webhook_url, org, name)
        return ST_WEBHOOK_ADDED, None

    r = create_hook(client, org, name, webhook_url=webhook_url, secret=secret)
    if r.status_code in (200, 201):
        return ST_WEBHOOK_ADDED, None
    return ST_WEBHOOK_FAILED, f"POST hook -> {r.status_code}: {r.text[:300]}"


def handle_repo(
    *,
    client: httpx.Client,
    repo_name: str,
    gitea_path: str,
    source_root: Path,
    webhook_url: str | None,
    webhook_secret: str,
    dry_run: bool,
) -> dict[str, Any]:
    row: dict[str, Any] = {
        "repo": repo_name,
        "repo_status": "-",
        "push_status": "-",
        "webhook_status": "-",
        "refs": "-",
        "error": None,
    }

    org, sep, name = gitea_path.partition("/")
    if not sep:
        row["repo_status"] = ST_API_ERROR
        row["error"] = f"bad path {gitea_path!r}"
        return row

    local_path = source_root / repo_name
    if not local_path.is_dir() or not (local_path / ".git").exists():
        row["repo_status"] = ST_LOCAL_MISSING
        LOG.warning("%s: no local clone at %s — skipping", repo_name, local_path)
        return row

    description = read_description(local_path)
    LOG.info("%s: description=%r", repo_name, description)

    status, err = ensure_repo_exists(
        client,
        org,
        name,
        description=description,
        dry_run=dry_run,
    )
    row["repo_status"] = status
    if err:
        row["error"] = err
        LOG.error("%s: %s", repo_name, err)
        return row

    LOG.info("%s: repo %s on Gitea", repo_name, status)

    remote_url = f"git@192.168.0.135:{org}/{name}.git"
    try:
        ensure_remote(local_path, "gitea", remote_url, dry_run=dry_run)
    except subprocess.CalledProcessError as exc:
        row["push_status"] = ST_PUSH_FAILED
        row["error"] = f"remote setup: {exc.stderr.strip() or exc}"
        LOG.error("%s: %s", repo_name, row["error"])
        return row

    ok, msg = push_mirror(local_path, "gitea", dry_run=dry_run)
    row["push_status"] = ST_PUSH_OK if ok else ST_PUSH_FAILED
    if not ok:
        row["error"] = msg
        LOG.error("%s: push failed: %s", repo_name, msg)
    else:
        LOG.info("%s: %s", repo_name, msg or ST_PUSH_OK)

    if webhook_url:
        wh_status, wh_err = ensure_webhook(
            client,
            org,
            name,
            webhook_url=webhook_url,
            secret=webhook_secret,
            dry_run=dry_run,
        )
        row["webhook_status"] = wh_status
        if wh_err:
            # Webhook errors don't overwrite a prior push error.
            row["error"] = row["error"] or wh_err
            LOG.error("%s: webhook: %s", repo_name, wh_err)
        else:
            LOG.info("%s: webhook %s", repo_name, wh_status)

    if not dry_run and ok:
        row["refs"] = verify_refs(local_path)
        LOG.info("%s: %s", repo_name, row["refs"])

    return row


# --------------------------------------------------------------------------- #
# CLI
# --------------------------------------------------------------------------- #


def parse_args(argv: list[str]) -> argparse.Namespace:
    here = Path(__file__).resolve()
    repo_root = here.parents[2]
    parser = argparse.ArgumentParser(
        prog="bootstrap-gitea-repos.py",
        description="One-shot push of MinimumBuilds ecosystem repos to local Gitea.",
        formatter_class=argparse.ArgumentDefaultsHelpFormatter,
    )
    parser.add_argument(
        "--repos-yaml",
        type=Path,
        default=repo_root / "atc" / "config" / "repos.yaml",
        help="Path to repos.yaml",
    )
    parser.add_argument(
        "--forges-yaml",
        type=Path,
        default=repo_root / "atc" / "config" / "forges.yaml",
        help="Path to forges.yaml",
    )
    parser.add_argument(
        "--source-root",
        type=Path,
        default=Path("/Users/tbarnes/repos"),
        help="Directory containing local clones (one subdir per repo)",
    )
    parser.add_argument(
        "--token",
        default=None,
        help="Gitea PAT. Overrides the forge's token_env (default: $GITEA_TOKEN).",
    )
    parser.add_argument(
        "--forge",
        default="gitea-local",
        help="Which forge entry in forges.yaml to target",
    )
    parser.add_argument(
        "--only",
        default=None,
        help="Comma-separated subset of repo names to process (others are ignored)",
    )
    parser.add_argument(
        "--webhook-url",
        default=None,
        help="If provided, register/ensure a webhook on each repo pointing at this URL.",
    )
    parser.add_argument(
        "--webhook-secret",
        default="GITEA_WEBHOOK_SECRET",
        help="Env var holding the shared webhook secret",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Log intended actions but skip writes (creates, pushes, hooks).",
    )
    parser.add_argument(
        "--verbose",
        "-v",
        action="store_true",
        help="Enable DEBUG logging",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(list(argv) if argv is not None else sys.argv[1:])

    logging.basicConfig(
        level=logging.DEBUG if args.verbose else logging.INFO,
        format="%(asctime)s  %(levelname)-5s  %(message)s",
        datefmt="%Y-%m-%d %H:%M:%S",
    )

    repos_yaml = load_yaml(args.repos_yaml)
    forges_yaml = load_yaml(args.forges_yaml)
    forge = load_forge(forges_yaml, args.forge)

    base_url = forge["base_url"]
    api_path = forge.get("api_path", "/api/v1")
    token_env = forge.get("token_env", "GITEA_TOKEN")
    token = args.token or os.environ.get(token_env)
    if not token:
        raise SystemExit(
            f"No Gitea token: pass --token or set ${token_env}. "
            f"(forge {args.forge} expects token in ${token_env}.)",
        )

    webhook_secret = ""
    if args.webhook_url:
        webhook_secret = os.environ.get(args.webhook_secret, "")
        if not webhook_secret and not args.dry_run:
            LOG.warning(
                "--webhook-url set but $%s is empty; webhook will be created "
                "with no secret. Consider setting it before pushing to prod.",
                args.webhook_secret,
            )

    only: set[str] | None = None
    if args.only:
        only = {s.strip() for s in args.only.split(",") if s.strip()}

    all_repos: dict[str, Any] = repos_yaml.get("repos", {}) or {}
    rows: list[dict[str, Any]] = []
    had_unexpected_error = False

    with gitea_client(token, base_url, api_path) as client:
        for repo_name in all_repos:
            if only is not None and repo_name not in only:
                continue

            forge_name = resolve_forge(repos_yaml, repo_name)
            if forge_name != args.forge:
                LOG.info(
                    "%s: pinned to forge %s (not %s) — skipping",
                    repo_name,
                    forge_name,
                    args.forge,
                )
                rows.append(
                    {
                        "repo": repo_name,
                        "repo_status": ST_SKIP_FORGE,
                        "push_status": "-",
                        "webhook_status": "-",
                        "refs": "-",
                        "error": None,
                    },
                )
                continue

            gitea_path = resolve_path(repos_yaml, repo_name)
            LOG.info("=== %s (%s) ===", repo_name, gitea_path)
            row = handle_repo(
                client=client,
                repo_name=repo_name,
                gitea_path=gitea_path,
                source_root=args.source_root,
                webhook_url=args.webhook_url,
                webhook_secret=webhook_secret,
                dry_run=args.dry_run,
            )
            rows.append(row)

            if row["repo_status"] in {ST_API_ERROR} or row["push_status"] == ST_PUSH_FAILED:
                had_unexpected_error = True
            if row["webhook_status"] == ST_WEBHOOK_FAILED:
                had_unexpected_error = True

    _print_summary(rows, dry_run=args.dry_run)
    return 1 if had_unexpected_error else 0


def _print_summary(rows: list[dict[str, Any]], *, dry_run: bool) -> None:
    if not rows:
        LOG.info("no repos processed")
        return
    width = max(len(r["repo"]) for r in rows)
    header_repo = "repo".ljust(width)
    banner = "DRY-RUN " if dry_run else ""
    print()
    print(f"==== {banner}Summary ====")
    print(f"{header_repo}  repo             push          webhook         refs")
    print(f"{'-' * width}  ---------------  ------------  --------------  --------------------------")
    for r in rows:
        print(
            f"{r['repo'].ljust(width)}  "
            f"{str(r['repo_status']).ljust(15)}  "
            f"{str(r['push_status']).ljust(12)}  "
            f"{str(r['webhook_status']).ljust(14)}  "
            f"{r['refs']}",
        )
        if r["error"]:
            print(f"{' ' * width}    error: {r['error']}")
    print()


if __name__ == "__main__":
    sys.exit(main() or 0)
