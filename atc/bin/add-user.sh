#!/bin/bash
# add-user.sh — mint a bearer token for a new Director or Overseer identity
# and register it in tokens.json.
#
# Usage:
#   add-user.sh [--role director|overseer] <username> [<host> [<arch>]]
#
# Default role is `director`. For director, host is required and arch is
# optional. For overseer, only username is needed (host is informational).
#
# Examples:
#   add-user.sh tbarnes Mac arm64
#   add-user.sh --role director jbarnes ThinkPad x86_64
#   add-user.sh --role overseer tbarnes
#
# Writes to $TOKENS_FILE (default /volume1/docker/atc/config/tokens.json).
# Creates the file if missing; otherwise appends a new entry.
# Refuses duplicate identities — revoke first by removing the stale entry.
# File mode is forced to 0644 so the container's `atc` user (uid 10000)
# can read it via the bind-mount.
#
# The bearer token is printed ONCE. Record it in a password manager or
# paste it straight into `claude mcp add` on the client host.

set -euo pipefail

ROLE="director"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --role)
            ROLE="${2:?--role requires a value}"
            shift 2
            ;;
        --*)
            echo "add-user.sh: unknown flag: $1" >&2
            exit 2
            ;;
        *)
            break
            ;;
    esac
done

if [[ $# -lt 1 ]]; then
    cat >&2 <<USAGE
usage: add-user.sh [--role director|overseer] <username> [<host> [<arch>]]

Examples:
  add-user.sh tbarnes Mac arm64
  add-user.sh --role overseer tbarnes
USAGE
    exit 2
fi

USR="$1"
HOST="${2:-}"
ARCH="${3:-}"

case "$ROLE" in
    director)
        if [[ -z "$HOST" ]]; then
            echo "add-user.sh: director requires <host>" >&2
            exit 2
        fi
        IDENTITY="director:workflow:${USR}:01"
        ;;
    overseer)
        IDENTITY="overseer:${USR}:01"
        ;;
    *)
        echo "add-user.sh: unsupported role: $ROLE (director|overseer)" >&2
        exit 2
        ;;
esac

TOKENS_FILE="${TOKENS_FILE:-/volume1/docker/atc/config/tokens.json}"
ATC_URL="${ATC_URL:-http://192.168.0.135:8765/sse}"
TOKEN="$(openssl rand -hex 32)"

ROLE="$ROLE" USR="$USR" HOST="$HOST" ARCH="$ARCH" \
IDENTITY="$IDENTITY" TOKEN="$TOKEN" TOKENS_FILE="$TOKENS_FILE" \
python3 - <<'PY'
import json
import os

path = os.environ["TOKENS_FILE"]
token = os.environ["TOKEN"]
entry = {
    "identity": os.environ["IDENTITY"],
    "role":     os.environ["ROLE"],
    "parent":   None,
    "host":     os.environ["HOST"] or None,
    "arch":     os.environ["ARCH"] or None,
}

data = {}
if os.path.exists(path):
    with open(path) as f:
        data = json.load(f)

for existing_tok, existing_entry in data.items():
    if existing_entry["identity"] == entry["identity"]:
        print(
            f"ERROR: identity {entry['identity']!r} already has a token "
            f"(starts with {existing_tok[:8]}…). "
            f"Revoke it first by removing that entry from {path}, "
            f"then re-run this script.",
        )
        raise SystemExit(1)

data[token] = entry

os.makedirs(os.path.dirname(path), exist_ok=True)
with open(path, "w") as f:
    json.dump(data, f, indent=2, sort_keys=False)
os.chmod(path, 0o644)
PY

cat <<EOF

Added ${ROLE} identity: ${IDENTITY} (host=${HOST:-n/a}, arch=${ARCH:-n/a})

On the user's workstation, once the ATC container is up, register the
server in Claude Code with:

  claude mcp add atc --transport sse -s user \\
    http://192.168.0.135:8765/sse \\
    -H "Authorization: Bearer ${TOKEN}"

(If the user already has an 'atc' entry for a different role, rename it
first with \`claude mcp remove atc -s user\` and re-add under a distinct
name like \`atc-overseer\`.)

The bearer token is only shown here, once. Record it now or re-mint by
removing the entry from ${TOKENS_FILE} and running this script again.
EOF
