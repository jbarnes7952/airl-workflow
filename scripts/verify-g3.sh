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

# macOS ships without GNU timeout; use gtimeout (brew install coreutils) or a passthrough.
if [[ "$(uname -s)" == "Darwin" ]] && ! command -v timeout >/dev/null 2>&1; then
    if command -v gtimeout >/dev/null 2>&1; then
        timeout() { gtimeout "$@"; }
    else
        timeout() { local _t="$1"; shift; "$@"; }
    fi
fi

if [[ $# -lt 2 ]]; then
    echo "Usage: verify-g3.sh <worker-id> <project>"
    exit 1
fi

WORKER_ID="$1"
PROJECT="$2"

# AIRLOS uses C toolchain — skip g3 verification
if [[ "$PROJECT" == "AIRLOS" ]]; then
    echo "Project $PROJECT does not use g3 — verification N/A."
    db_exec "$DB" "INSERT INTO compiler_checks (worker_id, project, verified) VALUES ('$WORKER_ID', '$PROJECT', 1);"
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
AIRL_STDLIB="$HOME/repos/AIRL/stdlib"
export AIRL_STDLIB

if [[ -x "$G3_PATH" ]]; then
    # Smoke-compile a trivial AIRL file to confirm g3 is functional, not just present.
    # A binary that OOMs on startup (e.g. TCO regression) will fail here even if executable.
    SMOKE_SRC=$(mktemp /tmp/g3-verify-XXXXXX.airl)
    SMOKE_BIN=$(mktemp /tmp/g3-verify-XXXXXX)
    printf '(print "g3-ok")' > "$SMOKE_SRC"
    if timeout 30 "$G3_PATH" -- "$SMOKE_SRC" -o "$SMOKE_BIN" > /tmp/g3-verify.log 2>&1; then
        ACTUAL=$(timeout 5 "$SMOKE_BIN" 2>&1 || true)
        if [[ "$ACTUAL" == "g3-ok" ]]; then
            VERIFIED=1
        else
            echo "WARNING: g3 compiled but output was '$ACTUAL' (expected 'g3-ok')"
        fi
    else
        rc=$?
        if [[ $rc -eq 124 ]]; then
            echo "WARNING: g3 timed out on smoke compile (OOM or TCO regression?)"
        else
            echo "WARNING: g3 failed to compile smoke test (exit $rc)"
        fi
        cat /tmp/g3-verify.log
    fi
    rm -f "$SMOKE_SRC" "$SMOKE_BIN" /tmp/g3-verify.log
fi

db_exec "$DB" "INSERT INTO compiler_checks (worker_id, project, verified) VALUES ('$WORKER_ID', '$PROJECT', $VERIFIED);"

if [[ "$VERIFIED" -eq 1 ]]; then
    echo "g3 compiler verified at $G3_PATH for project $PROJECT."
else
    echo "ERROR: g3 compiler NOT available or not functional at $G3_PATH"
    echo "Project $PROJECT requires g3. Build it first: cd ~/repos/AIRL && bash scripts/build-g3.sh"
    exit 1
fi
