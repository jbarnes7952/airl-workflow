#!/usr/bin/env bash
# Regenerate api-manifest.json after an AIRL merge.
# Called by merge.sh after successful AIRL merges.
# Safe to call multiple times (idempotent).

AIRL_REPO="$HOME/repos/AIRL"
AIRTOOLS="$HOME/repos/airtools/airtools"

# Only run if airtools binary exists
if [[ ! -x "$AIRTOOLS" ]]; then
    echo "[api-manifest] airtools not found at $AIRTOOLS — skipping manifest update"
    exit 0
fi

# Read airtools doc-gen flags by checking --help
# Known flags: --stdlib <dir>, --manifest <path>
cd "$AIRL_REPO"
# AIRL_ALLOW_EXEC=airl-driver enables builtin extraction via airl-driver --list-builtins.
# Without it doc-gen still runs but produces 0 builtins in the manifest.
AIRL_ALLOW_EXEC=airl-driver "$AIRTOOLS" doc-gen --stdlib stdlib --manifest api-manifest.json 2>&1 && \
    echo "[api-manifest] api-manifest.json regenerated (builtins included)" || \
    echo "[api-manifest] WARNING: doc-gen failed — manifest may be stale"
