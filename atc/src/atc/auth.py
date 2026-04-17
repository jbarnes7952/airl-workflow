"""Bearer-token loading and verification for ATC.

Tokens file shape (JSON):

    {
      "<opaque-token-string>": {
        "identity": "director:workflow:tbarnes:01",
        "role": "director",
        "parent": null
      },
      ...
    }

The opaque token string is what clients present in the Authorization header.
`identity`, `role`, and `parent` are what ATC uses to authorize tool calls.
"""

import json
from dataclasses import dataclass
from pathlib import Path


@dataclass(frozen=True)
class TokenRecord:
    identity: str
    role: str
    parent_identity: str | None


class InvalidTokenError(Exception):
    """Raised when a presented bearer token doesn't match any record."""


def load_tokens(path: str | Path) -> dict[str, TokenRecord]:
    """Read the tokens file into a token → TokenRecord mapping.

    Missing file is treated as an empty mapping — ATC can start without
    any tokens provisioned yet. In that state, every authenticated call
    will be rejected (no one can match), but the container stays up so
    tokens can be added and the daemon restarted.
    """
    p = Path(path)
    if not p.exists():
        return {}
    raw = json.loads(p.read_text())
    out: dict[str, TokenRecord] = {}
    for token, record in raw.items():
        out[token] = TokenRecord(
            identity=record["identity"],
            role=record["role"],
            parent_identity=record.get("parent"),
        )
    return out


def verify_token(
    token: str,
    tokens: dict[str, TokenRecord],
) -> TokenRecord:
    """Look up a bearer token; raise InvalidTokenError if unknown."""
    record = tokens.get(token)
    if record is None:
        raise InvalidTokenError("unknown bearer token")
    return record


def extract_bearer(authorization_header: str | None) -> str:
    """Parse an Authorization header, returning the bearer token portion."""
    if not authorization_header:
        raise InvalidTokenError("missing Authorization header")
    parts = authorization_header.split(None, 1)
    if len(parts) != 2 or parts[0].lower() != "bearer":
        raise InvalidTokenError("Authorization header must be 'Bearer <token>'")
    return parts[1].strip()
