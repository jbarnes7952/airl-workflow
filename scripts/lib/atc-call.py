#!/usr/bin/env python3
"""Minimal MCP SSE client CLI for ATC tool calls from shell hooks.

Usage: atc-call.py <tool_name> [--key value ...]

Reads ATC_CHILD_TOKEN and ATC_MCP_URL from environment.
Prints JSON result to stdout. Exits 0 on success, 1 on error.

Designed for one-shot use from SessionStart / Stop / EXIT trap hooks.
"""

import argparse
import asyncio
import json
import os
import sys


async def _call_tool(tool_name: str, kwargs: dict) -> dict:
    url = os.environ.get("ATC_MCP_URL", "http://192.168.0.135:8765/sse")
    token = os.environ.get("ATC_CHILD_TOKEN", "")

    from mcp.client.sse import sse_client
    from mcp import ClientSession

    headers = {"Authorization": f"Bearer {token}"}
    async with sse_client(url, headers=headers, timeout=10, sse_read_timeout=30) as (read, write):
        async with ClientSession(read, write) as session:
            await session.initialize()
            result = await session.call_tool(tool_name, kwargs)
            # result.content is a list of content blocks; we want the text
            if result.content:
                for block in result.content:
                    if hasattr(block, "text"):
                        try:
                            return json.loads(block.text)
                        except (json.JSONDecodeError, ValueError):
                            return {"text": block.text}
            return {}


def _parse_kwargs(remaining: list[str]) -> dict:
    kwargs = {}
    i = 0
    while i < len(remaining):
        arg = remaining[i]
        if arg.startswith("--"):
            key = arg[2:]
            if i + 1 < len(remaining) and not remaining[i + 1].startswith("--"):
                kwargs[key] = remaining[i + 1]
                i += 2
            else:
                kwargs[key] = True
                i += 1
        else:
            i += 1
    return kwargs


def main() -> None:
    parser = argparse.ArgumentParser(description="ATC MCP tool caller for hooks")
    parser.add_argument("tool_name", help="MCP tool to call")
    args, remaining = parser.parse_known_args()
    kwargs = _parse_kwargs(remaining)

    try:
        result = asyncio.run(_call_tool(args.tool_name, kwargs))
        print(json.dumps(result))
        sys.exit(0)
    except Exception as exc:
        print(f"error: {exc}", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
