"""atc-deployer — sidecar that claims and executes deploy_requests."""
from __future__ import annotations
import asyncio
import logging
import os
import subprocess
import sys

import asyncpg

logger = logging.getLogger("atc.deployer")

# Map of service name → docker image tag and restart command
SERVICE_MAP = {
    "atc":           ("atc:latest",           ["atc"]),
    "atc-overseer":  ("atc:latest",           ["atc-overseer"]),
    "atc-dashboard": ("atc:latest",           ["atc-dashboard"]),
    "atc-deployer":  ("atc:latest",           ["atc-deployer"]),
    "grafana":       ("grafana/grafana:latest", ["grafana"]),
    "loki":          ("grafana/loki:3.0.0",    ["loki"]),
    "promtail":      ("grafana/promtail:3.0.0", ["promtail"]),
}

# All atc-* services share the same image built from atc/
ATC_SERVICES = {"atc", "atc-overseer", "atc-dashboard", "atc-deployer"}

DOCKER      = os.environ.get("DOCKER_BIN", "/usr/local/bin/docker")
NAS_HOST    = os.environ.get("NAS_HOST", "192.168.0.135")
# REPO_PATH: host-visible path passed to `docker build` (docker daemon reads from host FS).
REPO_PATH   = os.environ.get("REPO_PATH", "/volume1/docker/airl-workflow")
POLL_SEC    = int(os.environ.get("DEPLOYER_POLL_SEC", "10"))
IDENTITY    = os.environ.get("ATC_IDENTITY", "deployer:airl-workflow:nas:01")
GITEA_URL   = os.environ.get("GITEA_URL", "http://192.168.0.135:8418/MinimumBuilds/airl-workflow.git")
# GIT_PATH: container-internal path used for git operations.  Defaults to the
# mounted NAS volume so git pull writes to the same tree that REPO_PATH exposes
# to the docker daemon on the host.
GIT_PATH    = os.environ.get("ATC_DEPLOYER_CHECKOUT", REPO_PATH)
BUILD_PATH  = os.environ.get("BUILD_PATH", "/tmp/airl-wf-build")
COMPOSE_FILE = os.environ.get(
    "COMPOSE_FILE",
    "/volume1/docker/airl-workflow/deploy/docker-compose.yml",
)
COMPOSE_BIN  = os.environ.get("COMPOSE_BIN", "/usr/local/bin/docker-compose")

_SELF_RECREATE = False


def _docker(cmd_args: list[str]) -> tuple[int, str]:
    """Run a docker command. Returns (exit_code, output)."""
    result = subprocess.run(
        [DOCKER] + cmd_args,
        capture_output=True, text=True, timeout=900,
    )
    return result.returncode, (result.stdout + result.stderr).strip()


def _git_sync() -> tuple[int, str]:
    """Pull latest code into GIT_PATH (container-internal). Returns (exit_code, output)."""
    import shutil
    # Disable terminal credential prompting — container has no TTY.
    # GIT_CONFIG_COUNT/KEY/VALUE bypasses the safe.directory ownership check
    # when the container user (atc) differs from the volume mount owner.
    git_env = {
        **os.environ,
        "GIT_TERMINAL_PROMPT": "0",
        "GIT_CONFIG_COUNT": "1",
        "GIT_CONFIG_KEY_0": "safe.directory",
        "GIT_CONFIG_VALUE_0": GIT_PATH,
    }
    git_dir = os.path.join(GIT_PATH, ".git")
    if os.path.isdir(git_dir):
        result = subprocess.run(
            ["git", "-C", GIT_PATH, "fetch", "--depth=1", "origin", "main"],
            capture_output=True, text=True, timeout=120, env=git_env,
        )
        if result.returncode == 0:
            result = subprocess.run(
                ["git", "-C", GIT_PATH, "reset", "--hard", "origin/main"],
                capture_output=True, text=True, timeout=120, env=git_env,
            )
    else:
        shutil.rmtree(GIT_PATH, ignore_errors=True)
        result = subprocess.run(
            ["git", "clone", "--depth=1", GITEA_URL, GIT_PATH],
            capture_output=True, text=True, timeout=120, env=git_env,
        )
    return result.returncode, (result.stdout + result.stderr).strip()


def _compose_up(services: list[str]) -> tuple[int, str]:
    """Recreate compose-managed containers with the current image."""
    result = subprocess.run(
        [COMPOSE_BIN, "-f", COMPOSE_FILE, "up", "-d", "--no-build"] + services,
        capture_output=True, text=True, timeout=120,
    )
    return result.returncode, (result.stdout + result.stderr).strip()


def _recreate_deployer() -> None:
    """Stop, rm, and re-run atc-deployer so it picks up the new image."""
    _docker(["stop", "atc-deployer"])
    _docker(["rm", "atc-deployer"])
    _docker([
        "run", "-d",
        "--name", "atc-deployer",
        "--restart", "unless-stopped",
        "--network", "host",
        "--user", "root",
        "-e", f"ATC_DB_URL={os.environ.get('ATC_DB_URL', 'postgresql://atc:atcpassword@127.0.0.1:5433/atc')}",
        "-e", f"DOCKER_BIN={DOCKER}",
        "-e", f"REPO_PATH={REPO_PATH}",
        "-e", f"GITEA_URL={GITEA_URL}",
        "-e", f"BUILD_PATH={BUILD_PATH}",
        "-e", f"COMPOSE_FILE={COMPOSE_FILE}",
        "-e", f"COMPOSE_BIN={COMPOSE_BIN}",
        "-e", f"DEPLOYER_POLL_SEC={str(POLL_SEC)}",
        "-e", f"ATC_IDENTITY={IDENTITY}",
        "-e", f"GIT_TERMINAL_PROMPT=0",
        "-e", f"GIT_CONFIG_COUNT=1",
        "-e", f"GIT_CONFIG_KEY_0=safe.directory",
        "-e", f"GIT_CONFIG_VALUE_0={GIT_PATH}",
        "-v", f"{DOCKER}:{DOCKER}:ro",
        "-v", "/var/run/docker.sock:/var/run/docker.sock",
        "-v", f"{COMPOSE_BIN}:{COMPOSE_BIN}:ro",
        "-v", f"{REPO_PATH}:{REPO_PATH}:ro",
        "atc:0.1.0", "atc-deployer",
    ])
    # New container is running; this process exits cleanly
    sys.exit(0)


def _deploy(targets: list[str]) -> tuple[int, str]:
    """Build and restart the requested targets. Returns (exit_code, log)."""
    log_lines: list[str] = []

    code, out = _git_sync()
    log_lines.append(f"[git sync] exit={code}\n{out}")
    if code != 0:
        return code, "\n".join(log_lines)

    # Determine if we need an atc image rebuild
    atc_targets = [t for t in targets if t in ATC_SERVICES]
    other_targets = [t for t in targets if t not in ATC_SERVICES]

    if atc_targets:
        logger.info("Building atc image for targets: %s", atc_targets)
        code, out = _docker([
            "build", "-t", "atc:latest",
            "-f", f"{REPO_PATH}/atc/Dockerfile",
            f"{REPO_PATH}/atc/"
        ])
        log_lines.append(f"[build atc] exit={code}\n{out}")
        if code != 0:
            return code, "\n".join(log_lines)

        # Also tag as atc:0.1.0 (used by compose-managed containers)
        _docker(["tag", "atc:latest", "atc:0.1.0"])

        # Recreate compose-managed containers (atc, atc-overseer, atc-dashboard)
        compose_targets = [t for t in atc_targets if t != "atc-deployer"]
        if compose_targets:
            code, out = _compose_up(compose_targets)
            log_lines.append(f"[compose up {' '.join(compose_targets)}] exit={code}\n{out}")
            if code != 0:
                return code, "\n".join(log_lines)

        # Flag self-recreation (must happen AFTER DB update in run())
        if "atc-deployer" in atc_targets:
            global _SELF_RECREATE
            _SELF_RECREATE = True

    for svc in other_targets:
        code, out = _docker(["restart", svc])
        log_lines.append(f"[restart {svc}] exit={code}\n{out}")
        if code != 0:
            return code, "\n".join(log_lines)

    return 0, "\n".join(log_lines)


async def run(pool: asyncpg.Pool) -> None:
    """Main polling loop."""
    # Register deployer agent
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

    logger.info("atc-deployer started, polling every %ds", POLL_SEC)

    while True:
        try:
            async with pool.acquire() as conn:
                # Heartbeat
                await conn.execute(
                    "UPDATE agents SET heartbeat_at=now(), updated_at=now() WHERE identity=$1",
                    IDENTITY,
                )
                # Claim oldest pending row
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
                exit_code, log_excerpt = _deploy(targets)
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
                    _recreate_deployer()  # calls sys.exit(0)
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
