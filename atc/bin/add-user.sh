#!/bin/bash
# add-user.sh — mint a bearer token for a new Director, Overseer, or
# Deployer identity and register it in tokens.json.
#
# Usage:
#   add-user.sh [--role director|overseer|deployer] <arg1> [<arg2> [<arg3>]]
#
# Default role is `director`.
#
# Role argument shapes:
#   director  <username> <host> [<arch>]     identity: director:workflow:<user>:01
#   overseer  <username>                     identity: overseer:<user>:01
#   deployer  [<host>] [<instance>]          identity: deployer:<host>:<instance>
#                                            host defaults to "nas", instance to "01"
#
# Examples:
#   add-user.sh tbarnes Mac arm64
#   add-user.sh --role director jbarnes ThinkPad x86_64
#   add-user.sh --role overseer tbarnes
#   add-user.sh --role deployer              # → deployer:nas:01
#   add-user.sh --role deployer nas 01       # explicit form
#
# Writes to $TOKENS_FILE (default /volume1/docker/atc/config/tokens.json).
# Creates the file if missing; otherwise appends a new entry.
# Refuses duplicate identities — revoke first by removing the stale entry.
# File mode is forced to 0644 so the container's `atc` user (uid 10000)
# can read it via the bind-mount.
#
# The bearer token is printed ONCE. Record it in a password manager or
# paste it straight into `claude mcp add` on the client host (for the
# deployer role, export it as ATC_BEARER_TOKEN in the sidecar env).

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

# Role-specific positional parsing.
USR=""
HOST=""
ARCH=""
INSTANCE=""

case "$ROLE" in
    director)
        if [[ $# -lt 1 ]]; then
            cat >&2 <<USAGE
usage: add-user.sh [--role director] <username> <host> [<arch>]

Examples:
  add-user.sh tbarnes Mac arm64
  add-user.sh --role director jbarnes ThinkPad x86_64
USAGE
            exit 2
        fi
        USR="$1"
        HOST="${2:-}"
        ARCH="${3:-}"
        if [[ -z "$HOST" ]]; then
            echo "add-user.sh: director requires <host>" >&2
            exit 2
        fi
        IDENTITY="director:workflow:${USR}:01"
        ;;
    overseer)
        if [[ $# -lt 1 ]]; then
            cat >&2 <<USAGE
usage: add-user.sh --role overseer <username>

Example:
  add-user.sh --role overseer tbarnes
USAGE
            exit 2
        fi
        USR="$1"
        IDENTITY="overseer:${USR}:01"
        ;;
    deployer)
        # Deployer identity is host+instance, not user-based.
        HOST="${1:-nas}"
        INSTANCE="${2:-01}"
        IDENTITY="deployer:${HOST}:${INSTANCE}"
        ;;
    *)
        echo "add-user.sh: unsupported role: $ROLE (director|overseer|deployer)" >&2
        exit 2
        ;;
esac

TOKENS_FILE="${TOKENS_FILE:-/volume1/docker/atc/config/tokens.json}"
ATC_URL="${ATC_URL:-http://192.168.0.135:8765/sse}"
TOKEN="$(openssl rand -hex 32)"

ROLE="$ROLE" USR="$USR" HOST="$HOST" ARCH="$ARCH" INSTANCE="$INSTANCE" \
IDENTITY="$IDENTITY" TOKEN="$TOKEN" TOKENS_FILE="$TOKENS_FILE" \
python3 - <<'PY'
import json
import os

path = os.environ["TOKENS_FILE"]
token = os.environ["TOKEN"]
role = os.environ["ROLE"]

entry = {
    "identity": os.environ["IDENTITY"],
    "role":     role,
    "parent":   None,
    "host":     os.environ["HOST"] or None,
    "arch":     os.environ["ARCH"] or None,
}

# Deployer identity key is host+instance; arch is not meaningful for
# a sidecar container, so omit it to keep the entry clean.
if role == "deployer":
    entry.pop("arch", None)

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

if [[ "$ROLE" == "deployer" ]]; then
    cat <<EOF

Added deployer identity: ${IDENTITY} (host=${HOST}, instance=${INSTANCE})

Register this bearer on the NAS for the atc-deployer sidecar:

  echo "ATC_BEARER_TOKEN=${TOKEN}" >> /volume1/docker/atc/env/atc.env
  docker compose -f /volume1/docker/airl-workflow/deploy/docker-compose.yml \\
    up -d --build atc-deployer

The bearer token is only shown here, once. Record it now or re-mint by
removing the entry from ${TOKENS_FILE} and running this script again.
EOF
else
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
fi
