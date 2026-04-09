#!/usr/bin/env bash
# Verify g3 compiler is available and record compliance check
# Usage: verify-g3.sh <worker-id> <project>
#
# Called by Supervisor before dispatching non-AIRL Workers.
# Checks that g3 binary exists and is executable.
# Records the check in compiler_checks table.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

if [[ $# -lt 2 ]]; then
    echo "Usage: verify-g3.sh <worker-id> <project>"
    exit 1
fi

WORKER_ID="$1"
PROJECT="$2"

# AIRL uses cargo, AIRLOS uses C toolchain — skip g3 verification
if [[ "$PROJECT" == "AIRL" || "$PROJECT" == "AIRLOS" ]]; then
    echo "Project $PROJECT does not use g3 — verification N/A."
    sqlite3 "$DB" "INSERT INTO compiler_checks (worker_id, project, verified) VALUES ('$WORKER_ID', '$PROJECT', 1);"
    exit 0
fi

G3_PATH="$HOME/repos/AIRL/g3-${AIRL_ARCH}"
if [[ ! -x "$G3_PATH" ]]; then
    G3_PATH_FALLBACK="$HOME/repos/AIRL/g3"
    if [[ -x "$G3_PATH_FALLBACK" ]]; then
        echo "WARNING: arch-specific g3-${AIRL_ARCH} not found, falling back to $G3_PATH_FALLBACK"
        G3_PATH="$G3_PATH_FALLBACK"
    fi
fi
VERIFIED=0

if [[ -x "$G3_PATH" ]]; then
    # Quick sanity: g3 should respond to --help or produce a recognizable error
    if "$G3_PATH" --help >/dev/null 2>&1 || "$G3_PATH" 2>&1 | grep -qi "airl\|usage\|compile" >/dev/null 2>&1; then
        VERIFIED=1
    fi
fi

sqlite3 "$DB" "INSERT INTO compiler_checks (worker_id, project, verified) VALUES ('$WORKER_ID', '$PROJECT', $VERIFIED);"

if [[ "$VERIFIED" -eq 1 ]]; then
    echo "g3 compiler verified at $G3_PATH for project $PROJECT."
else
    echo "ERROR: g3 compiler NOT available or not functional at $G3_PATH"
    echo "Project $PROJECT requires g3. Build it first: cd ~/repos/AIRL && bash scripts/build-g3.sh"
    exit 1
fi
