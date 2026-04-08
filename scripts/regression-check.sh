#!/usr/bin/env bash
# Post-merge regression check — thin wrapper around cascade.sh
# Usage: regression-check.sh <merged-project> [--fix-only]
#
# Maintained for backward compatibility. All logic is in cascade.sh.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

PROJECT="${1:-}"
FIX_ONLY="${2:-}"

if [[ -z "$PROJECT" ]]; then
    echo "Usage: regression-check.sh <merged-project> [--fix-only]"
    exit 1
fi

ARGS=("$PROJECT")
if [[ "$FIX_ONLY" == "--fix-only" ]]; then
    ARGS+=("--direct-only")
fi

exec bash "$SCRIPT_DIR/cascade.sh" "${ARGS[@]}"
