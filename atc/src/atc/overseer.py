"""ATC Overseer daemon entrypoint.

Phase 3 scaffold placeholder. The Overseer is a separate long-running
process (same image, different entrypoint) that consolidates escalations
across Directors, owns the event-stream tail, and monitors heartbeats.
Concrete tools land in Phase 3.

For now this is a no-op that stays alive so Docker doesn't restart-loop
the container. Once Phase 3 lands we replace the sleep with the real
MCP server loop (same FastMCP wiring as server.py, different tool set).
"""

from __future__ import annotations

import logging
import signal
import time


def main() -> None:
    logging.basicConfig(
        level="INFO",
        format="%(asctime)s %(levelname)s atc.overseer: %(message)s",
    )
    logging.info("atc-overseer: Phase 3 scaffold; idle pending tool implementation")

    stopped = False

    def _handle(_sig, _frm):
        nonlocal stopped
        logging.info("atc-overseer: stop signal received")
        stopped = True

    signal.signal(signal.SIGTERM, _handle)
    signal.signal(signal.SIGINT, _handle)

    while not stopped:
        time.sleep(60)

    logging.info("atc-overseer: exiting cleanly")


if __name__ == "__main__":
    main()
