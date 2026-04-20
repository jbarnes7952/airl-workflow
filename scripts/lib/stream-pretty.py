#!/usr/bin/env python3
"""Human-readable filter for `claude --output-format=stream-json --verbose`.

Reads JSON lines on stdin, prints one short line per significant event so
operators tailing a tmux pane can follow what the agent is doing without
parsing raw JSON.

Filtered out: hook lifecycle noise, partial-message chunks, rate-limit
events. Kept: assistant text, tool calls, tool results, init banner,
final result.
"""
from __future__ import annotations

import json
import sys
from typing import Any


_COLOR = sys.stdout.isatty()
_C = {
    "reset":  "\033[0m"  if _COLOR else "",
    "dim":    "\033[2m"  if _COLOR else "",
    "cyan":   "\033[36m" if _COLOR else "",
    "green":  "\033[32m" if _COLOR else "",
    "red":    "\033[31m" if _COLOR else "",
    "yellow": "\033[33m" if _COLOR else "",
    "bold":   "\033[1m"  if _COLOR else "",
}

CLIP = 240  # max chars per emitted line body


def clip(s: str) -> str:
    s = " ".join(s.split())
    return s if len(s) <= CLIP else s[: CLIP - 1] + "…"


def fmt_args(args: dict[str, Any]) -> str:
    if not args:
        return ""
    parts: list[str] = []
    for k, v in args.items():
        sv = json.dumps(v, default=str) if not isinstance(v, str) else v
        parts.append(f"{k}={clip(sv)[:80]}")
    return " ".join(parts)


def handle(evt: dict[str, Any]) -> None:
    t = evt.get("type")

    if t == "system":
        sub = evt.get("subtype")
        if sub == "init":
            print(f"{_C['bold']}[init]{_C['reset']} session={evt.get('session_id', '?')[:8]} "
                  f"cwd={evt.get('cwd', '?')}", flush=True)
        # hook_started / hook_response: silently dropped
        return

    if t == "assistant":
        msg = evt.get("message", {})
        for block in msg.get("content", []):
            btype = block.get("type")
            if btype == "text":
                txt = block.get("text", "").strip()
                if txt:
                    print(f"[asst] {clip(txt)}", flush=True)
            elif btype == "tool_use":
                name = block.get("name", "?")
                args = block.get("input", {}) or {}
                print(f"  {_C['cyan']}→ {name}({fmt_args(args)}){_C['reset']}", flush=True)
            elif btype == "thinking":
                txt = block.get("thinking", "").strip()
                if txt:
                    print(f"  {_C['dim']}[think] {clip(txt)}{_C['reset']}", flush=True)
        return

    if t == "user":
        msg = evt.get("message", {})
        content = msg.get("content", [])
        if isinstance(content, str):
            return
        for block in content:
            if block.get("type") == "tool_result":
                body = block.get("content")
                if isinstance(body, list):
                    body = " ".join(
                        b.get("text", "") for b in body if b.get("type") == "text"
                    )
                elif body is None:
                    body = ""
                is_err = block.get("is_error")
                err_marker = " (error)" if is_err else ""
                color = _C["red"] if is_err else _C["green"]
                print(f"  {color}← result{err_marker}: {clip(str(body))}{_C['reset']}", flush=True)
        return

    if t == "result":
        sub = evt.get("subtype", "?")
        ms = evt.get("duration_ms", 0)
        cost = evt.get("total_cost_usd", 0)
        usage = evt.get("usage") or {}
        tok_in  = usage.get("input_tokens", 0)
        tok_out = usage.get("output_tokens", 0)
        cache_r = usage.get("cache_read_input_tokens", 0)
        cache_w = usage.get("cache_creation_input_tokens", 0)
        parts = [f"[done] {sub} duration={ms}ms cost=${cost:.4f}",
                 f"in={tok_in} out={tok_out}"]
        if cache_r:
            parts.append(f"cache_read={cache_r}")
        if cache_w:
            parts.append(f"cache_write={cache_w}")
        print(f"{_C['bold']}{_C['green']}" + " ".join(parts) + _C["reset"], flush=True)

        # Write usage to a temp file so callers can report to ATC
        import os, pathlib
        identity = os.environ.get("ATC_IDENTITY", "")
        if identity:
            usage_file = pathlib.Path(f"/tmp/atc-usage-{identity.replace(':', '_')}.json")
            try:
                usage_file.write_text(json.dumps({
                    "tokens_in": tok_in,
                    "tokens_out": tok_out,
                    "turns": 1,
                    "identity": identity,
                }))
            except OSError:
                pass
        return

    # rate_limit_event, etc — skip


def main() -> int:
    for raw in sys.stdin:
        raw = raw.strip()
        if not raw:
            continue
        try:
            evt = json.loads(raw)
        except json.JSONDecodeError:
            print(f"{_C['yellow']}[raw] {clip(raw)}{_C['reset']}", flush=True)
            continue
        try:
            handle(evt)
        except Exception as exc:  # noqa: BLE001
            print(f"{_C['yellow']}[filter-err] {exc}: {clip(raw)}{_C['reset']}", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
