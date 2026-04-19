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
REPO_PATH   = os.environ.get("REPO_PATH", "/volume1/docker/airl-workflow")
POLL_SEC    = int(os.environ.get("DEPLOYER_POLL_SEC", "10"))
IDENTITY    = os.environ.get("ATC_IDENTITY", "deployer:airl-workflow:nas:01")


def _ssh(cmd: str) -> tuple[int, str]:
    """Run a shell command on the NAS via SSH. Returns (exit_code, output)."""
    result = subprocess.run(
        ["ssh", NAS_HOST, cmd],
        capture_output=True, text=True, timeout=300,
    )
    return result.returncode, (result.stdout + result.stderr).strip()


def _deploy(targets: list[str]) -> tuple[int, str]:
    """Build and restart the requested targets. Returns (exit_code, log)."""
    log_lines: list[str] = []

    # Determine if we need an atc image rebuild
    atc_targets = [t for t in targets if t in ATC_SERVICES]
    other_targets = [t for t in targets if t not in ATC_SERVICES]

    if atc_targets:
        logger.info("Building atc image for targets: %s", atc_targets)
        code, out = _ssh(
            f"sudo -n {DOCKER} build -t atc:latest -f {REPO_PATH}/atc/Dockerfile {REPO_PATH}/atc/"
        )
        log_lines.append(f"[build atc] exit={code}\n{out}")
        if code != 0:
            return code, "\n".join(log_lines)
        # Restart atc containers
        containers = " ".join(atc_targets)
        code, out = _ssh(f"sudo -n {DOCKER} restart {containers}")
        log_lines.append(f"[restart {containers}] exit={code}\n{out}")
        if code != 0:
            return code, "\n".join(log_lines)

    for svc in other_targets:
        code, out = _ssh(f"sudo -n {DOCKER} restart {svc}")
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
        except Exception as exc:
            logger.exception("Deployer loop error: %s", exc)

        await asyncio.sleep(POLL_SEC)


async def _main() -> None:
    db_url = os.environ.get(
        "ATC_DB_URL",
        "postgresql://atc:atcpassword@127.0.0.1:5432/atc",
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
