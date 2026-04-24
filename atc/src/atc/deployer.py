"""atc-deployer — sidecar that claims and executes deploy_requests."""
from __future__ import annotations
import asyncio
import glob
import logging
import os
import shutil
import sys

import asyncpg

logger = logging.getLogger("atc.deployer")

SERVICE_MAP = {
    "atc":           ("atc:latest",           ["atc"]),
    "atc-overseer":  ("atc:latest",           ["atc-overseer"]),
    "atc-dashboard": ("atc:latest",           ["atc-dashboard"]),
    "atc-deployer":  ("atc:latest",           ["atc-deployer"]),
    "grafana":       ("grafana/grafana:latest", ["grafana"]),
    "loki":          ("grafana/loki:3.0.0",    ["loki"]),
    "promtail":      ("grafana/promtail:3.0.0", ["promtail"]),
}

ATC_SERVICES = {"atc", "atc-overseer", "atc-dashboard", "atc-deployer"}

# Targets that need only a git sync — no image build, no container restart.
# Files are served from a volume mount so they're live after sync.
WEB_ONLY_TARGETS = {"web"}

DOCKER          = os.environ.get("DOCKER_BIN", "/usr/local/bin/docker")
NAS_HOST        = os.environ.get("NAS_HOST", "192.168.0.135")
POLL_SEC        = int(os.environ.get("DEPLOYER_POLL_SEC", "10"))
IDENTITY        = os.environ.get("ATC_IDENTITY", "deployer:airl-workflow:nas:01")
GITEA_URL       = os.environ.get("GITEA_URL", "http://192.168.0.135:8418/MinimumBuilds/airl-workflow.git")
GIT_PATH        = os.environ.get("ATC_DEPLOYER_CHECKOUT", "/srv/airl-workflow")
REPO_PATH       = GIT_PATH
BUILD_PATH      = os.environ.get("BUILD_PATH", "/tmp/airl-wf-build")
COMPOSE_FILE    = os.environ.get("COMPOSE_FILE", f"{GIT_PATH}/deploy/docker-compose.yml")
COMPOSE_BIN     = os.environ.get("COMPOSE_BIN", "/usr/local/bin/docker-compose")
CONFIG_DST_DIR  = os.environ.get("CONFIG_DST_DIR", "/volume1/docker/atc/config")

HEARTBEAT_SEC = 30

_SELF_RECREATE = False


async def _run(cmd: list[str], timeout: int = 900, extra_env: dict | None = None) -> tuple[int, str]:
    """Run a command asynchronously without blocking the event loop."""
    env = {**os.environ, **(extra_env or {})}
    try:
        proc = await asyncio.create_subprocess_exec(
            *cmd,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
            env=env,
        )
        stdout, stderr = await asyncio.wait_for(proc.communicate(), timeout=timeout)
        return proc.returncode, (stdout + stderr).decode(errors="replace").strip()
    except asyncio.TimeoutError:
        try:
            proc.kill()
        except Exception:
            pass
        return 1, f"[timeout after {timeout}s]"
    except Exception as exc:
        return 1, str(exc)


async def _docker(cmd_args: list[str]) -> tuple[int, str]:
    return await _run([DOCKER] + cmd_args, timeout=900)


async def _git_sync() -> tuple[int, str]:
    import shutil
    git_env = {
        "GIT_TERMINAL_PROMPT": "0",
        "GIT_CONFIG_COUNT": "1",
        "GIT_CONFIG_KEY_0": "safe.directory",
        "GIT_CONFIG_VALUE_0": GIT_PATH,
    }
    git_dir = os.path.join(GIT_PATH, ".git")
    if os.path.isdir(git_dir):
        code, out = await _run(
            ["git", "-C", GIT_PATH, "fetch", "--depth=1", "origin", "main"],
            timeout=120, extra_env=git_env,
        )
        if code == 0:
            code, out2 = await _run(
                ["git", "-C", GIT_PATH, "reset", "--hard", "origin/main"],
                timeout=120, extra_env=git_env,
            )
            out = out + "\n" + out2
    else:
        shutil.rmtree(GIT_PATH, ignore_errors=True)
        code, out = await _run(
            ["git", "clone", "--depth=1", GITEA_URL, GIT_PATH],
            timeout=120, extra_env=git_env,
        )
    return code, out


async def _compose_up(services: list[str]) -> tuple[int, str]:
    return await _run(
        [COMPOSE_BIN, "-f", COMPOSE_FILE, "up", "-d", "--no-build"] + services,
        timeout=120,
    )


def _recreate_deployer() -> None:
    # `docker stop <self>` kills this process before rm/run can execute, and
    # marks the container "explicitly stopped" so restart:unless-stopped won't
    # revive it. Exiting cleanly instead lets the compose restart policy
    # restart the container with the freshly-tagged atc:0.1.0 image.
    logger.info("Self-update: exiting so restart:unless-stopped picks up new image")
    sys.exit(0)


def _sync_config(src_dir: str, dst_dir: str) -> list[str]:
    """Copy *.yaml from src_dir into dst_dir; skip byte-identical files.

    Returns a list of log lines. Raises RuntimeError if any copy fails so
    the caller can fail the deploy rather than silently running stale config.
    """
    pattern = os.path.join(src_dir, "*.yaml")
    sources = glob.glob(pattern)
    lines: list[str] = []
    for src in sorted(sources):
        fname = os.path.basename(src)
        dst = os.path.join(dst_dir, fname)
        try:
            if os.path.isfile(dst):
                with open(src, "rb") as f:
                    src_bytes = f.read()
                with open(dst, "rb") as f:
                    dst_bytes = f.read()
                if src_bytes == dst_bytes:
                    lines.append(f"[config sync] {fname}: unchanged")
                    continue
            shutil.copy2(src, dst)
            lines.append(f"[config sync] {fname}: copied")
        except Exception as exc:
            raise RuntimeError(
                f"config sync failed for {fname}: {exc}"
            ) from exc
    return lines


async def _deploy(targets: list[str]) -> tuple[int, str]:
    log_lines: list[str] = []

    code, out = await _git_sync()
    log_lines.append(f"[git sync] exit={code}\n{out}")
    if code != 0:
        return code, "\n".join(log_lines)

    # Sync atc/config/*.yaml from the checkout to the host config dir so
    # the running atc container picks them up on next restart. Fail the
    # deploy if the copy fails — silent config drift is worse than a
    # visible deploy failure.
    config_src = os.path.join(REPO_PATH, "atc", "config")
    try:
        sync_lines = _sync_config(config_src, CONFIG_DST_DIR)
        log_lines.extend(sync_lines)
    except RuntimeError as exc:
        log_lines.append(f"[config sync] FAILED: {exc}")
        return 1, "\n".join(log_lines)

    # web-only target: git sync already updated the volume-mounted files, done.
    if all(t in WEB_ONLY_TARGETS for t in targets):
        log_lines.append("[web] git sync complete — volume-mounted files live")
        return 0, "\n".join(log_lines)

    atc_targets   = [t for t in targets if t in ATC_SERVICES]
    other_targets = [t for t in targets if t not in ATC_SERVICES and t not in WEB_ONLY_TARGETS]

    if atc_targets:
        logger.info("Building atc image for targets: %s", atc_targets)
        code, out = await _docker([
            "build", "-t", "atc:latest",
            "-f", f"{REPO_PATH}/atc/Dockerfile",
            f"{REPO_PATH}/atc/"
        ])
        log_lines.append(f"[build atc] exit={code}\n{out}")
        if code != 0:
            return code, "\n".join(log_lines)

        await _docker(["tag", "atc:latest", "atc:0.1.0"])

        compose_targets = [t for t in atc_targets if t != "atc-deployer"]
        if compose_targets:
            code, out = await _compose_up(compose_targets)
            log_lines.append(f"[compose up {' '.join(compose_targets)}] exit={code}\n{out}")
            if code != 0:
                return code, "\n".join(log_lines)

        if "atc-deployer" in atc_targets:
            global _SELF_RECREATE
            _SELF_RECREATE = True

    for svc in other_targets:
        code, out = await _docker(["restart", svc])
        log_lines.append(f"[restart {svc}] exit={code}\n{out}")
        if code != 0:
            return code, "\n".join(log_lines)

    return 0, "\n".join(log_lines)


async def _heartbeat_loop(pool: asyncpg.Pool) -> None:
    """Runs every HEARTBEAT_SEC independently of deploy work."""
    while True:
        await asyncio.sleep(HEARTBEAT_SEC)
        try:
            async with pool.acquire() as conn:
                await conn.execute(
                    "UPDATE agents SET heartbeat_at=now(), updated_at=now() WHERE identity=$1",
                    IDENTITY,
                )
        except Exception as exc:
            logger.warning("Heartbeat failed: %s", exc)


async def run(pool: asyncpg.Pool) -> None:
    async with pool.acquire() as conn:
        try:
            await conn.execute(
                """
                INSERT INTO agents (identity, role, project, status, heartbeat_at, updated_at)
                VALUES ($1, 'deployer', 'airl-workflow', 'active', now(), now())
                ON CONFLICT (identity) DO UPDATE
                  SET status='active', heartbeat_at=now(), updated_at=now()
                """,
                IDENTITY,
            )
        except Exception as exc:
            logger.warning("Could not register deployer agent: %s", exc)

    asyncio.create_task(_heartbeat_loop(pool))

    logger.info("atc-deployer started, polling every %ds", POLL_SEC)

    while True:
        try:
            async with pool.acquire() as conn:
                row = await conn.fetchrow(
                    """
                    UPDATE deploy_requests
                       SET status='running', claimed_by=$1, claimed_at=now()
                     WHERE id = (
                       SELECT id FROM deploy_requests
                        WHERE status='pending'
                        ORDER BY created_at
                        LIMIT 1
                        FOR UPDATE SKIP LOCKED
                     )
                     RETURNING *
                    """,
                    IDENTITY,
                )

            if row:
                targets = list(row["targets"])
                logger.info("Claimed deploy id=%d targets=%s", row["id"], targets)
                exit_code, log_excerpt = await _deploy(targets)
                status = "completed" if exit_code == 0 else "failed"
                logger.info("Deploy id=%d finished: %s (exit=%d)", row["id"], status, exit_code)

                async with pool.acquire() as conn:
                    await conn.execute(
                        """
                        UPDATE deploy_requests
                           SET status=$1, exit_code=$2, log_excerpt=$3,
                               completed_at=now()
                         WHERE id=$4
                        """,
                        status, exit_code, log_excerpt[-8000:], row["id"],
                    )
                if _SELF_RECREATE:
                    logger.info("Self-recreating atc-deployer with new image")
                    _recreate_deployer()
        except Exception as exc:
            logger.exception("Deployer loop error: %s", exc)

        await asyncio.sleep(POLL_SEC)


async def _main() -> None:
    db_url = os.environ.get(
        "ATC_DB_URL",
        "postgresql://atc:atcpassword@127.0.0.1:5433/atc",
    )
    pool = await asyncpg.create_pool(db_url, min_size=1, max_size=3)
    await run(pool)


def main() -> None:
    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s %(name)s %(levelname)s %(message)s",
    )
    asyncio.run(_main())


if __name__ == "__main__":
    main()
