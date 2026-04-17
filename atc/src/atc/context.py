"""Per-request auth context shared from HTTP middleware to tool handlers.

Starlette middleware resolves the bearer token to a TokenRecord and calls
`caller_var.set(record)` before invoking the downstream handler. MCP tool
functions retrieve it with `current_caller()` or `require_caller(role=...)`.

Contextvars inherit across `await` within the same asyncio task, so this
Just Works for the request → middleware → FastMCP dispatch → tool flow.
"""

from __future__ import annotations

from contextvars import ContextVar

from atc.auth import TokenRecord

caller_var: ContextVar[TokenRecord | None] = ContextVar("atc_caller", default=None)


def current_caller() -> TokenRecord | None:
    return caller_var.get()


def require_caller(role: str | None = None) -> TokenRecord:
    """Return the calling agent or raise PermissionError.

    If `role` is given, also enforces that the caller's role matches.
    """
    caller = caller_var.get()
    if caller is None:
        raise PermissionError("no authenticated caller in context")
    if role is not None and caller.role != role:
        raise PermissionError(
            f"this tool requires role={role!r}, caller is {caller.role!r}",
        )
    return caller
