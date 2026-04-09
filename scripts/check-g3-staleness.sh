#!/usr/bin/env bash
# Check if g3 binary is stale relative to the AIRL runtime
# Usage: check-g3-staleness.sh [--fail]
#
# Compares modification times of libairl_rt.a and crates/airl-rt/ source
# against the g3 binary. If g3 is older, it needs rebuilding.
#
# --fail: Exit with error code 1 if stale (for use in submission gates)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/lib/user.sh"

AIRL_ROOT="$HOME/repos/AIRL"
G3="$AIRL_ROOT/g3-${AIRL_ARCH}"
if [[ ! -f "$G3" ]]; then
    G3_FALLBACK="$AIRL_ROOT/g3"
    if [[ -f "$G3_FALLBACK" ]]; then
        echo "WARNING: arch-specific g3-${AIRL_ARCH} not found, falling back to $G3_FALLBACK"
        G3="$G3_FALLBACK"
    fi
fi
FAIL_MODE="${1:-}"

if [[ ! -f "$G3" ]]; then
    echo "ERROR: g3 binary not found at $G3"
    echo "Build it: cd $AIRL_ROOT && bash scripts/build-g3.sh"
    exit 1
fi

G3_MTIME=$(stat -c %Y "$G3" 2>/dev/null || stat -f %m "$G3" 2>/dev/null)
STALE=0
STALE_REASONS=""

# Check libairl_rt.a (the static library linked into user binaries)
RT_LIB=$(find "$AIRL_ROOT/target" -name "libairl_rt.a" -type f 2>/dev/null | head -1)
if [[ -n "$RT_LIB" ]]; then
    RT_MTIME=$(stat -c %Y "$RT_LIB" 2>/dev/null || stat -f %m "$RT_LIB" 2>/dev/null)
    if [[ "$RT_MTIME" -gt "$G3_MTIME" ]]; then
        STALE=1
        STALE_REASONS="$STALE_REASONS\n  - libairl_rt.a is newer than g3"
    fi
fi

# Check airl-rt source files
while IFS= read -r -d '' src_file; do
    SRC_MTIME=$(stat -c %Y "$src_file" 2>/dev/null || stat -f %m "$src_file" 2>/dev/null)
    if [[ "$SRC_MTIME" -gt "$G3_MTIME" ]]; then
        STALE=1
        STALE_REASONS="$STALE_REASONS\n  - ${src_file#$AIRL_ROOT/} is newer than g3"
        break  # One is enough to know it's stale
    fi
done < <(find "$AIRL_ROOT/crates/airl-rt/src" -name "*.rs" -print0 2>/dev/null)

# Check bootstrap AIRL files (changes here also require g3 rebuild)
for bootstrap_file in lexer.airl parser.airl bc_compiler.airl g3_compiler.airl; do
    BF="$AIRL_ROOT/bootstrap/$bootstrap_file"
    if [[ -f "$BF" ]]; then
        BF_MTIME=$(stat -c %Y "$BF" 2>/dev/null || stat -f %m "$BF" 2>/dev/null)
        if [[ "$BF_MTIME" -gt "$G3_MTIME" ]]; then
            STALE=1
            STALE_REASONS="$STALE_REASONS\n  - bootstrap/$bootstrap_file is newer than g3"
        fi
    fi
done

# Check libairl_runtime.a (the full runtime linked into g3 itself)
RUNTIME_LIB=$(find "$AIRL_ROOT/target" -name "libairl_runtime.a" -type f 2>/dev/null | head -1)
if [[ -n "$RUNTIME_LIB" ]]; then
    RUNTIME_MTIME=$(stat -c %Y "$RUNTIME_LIB" 2>/dev/null || stat -f %m "$RUNTIME_LIB" 2>/dev/null)
    if [[ "$RUNTIME_MTIME" -gt "$G3_MTIME" ]]; then
        STALE=1
        STALE_REASONS="$STALE_REASONS\n  - libairl_runtime.a is newer than g3"
    fi
fi

G3_DATE=$(date -d "@$G3_MTIME" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || date -r "$G3_MTIME" '+%Y-%m-%d %H:%M:%S' 2>/dev/null)

if [[ "$STALE" -eq 1 ]]; then
    echo "WARNING: g3 binary is STALE (built: $G3_DATE)"
    echo -e "Reasons:$STALE_REASONS"
    echo ""
    echo "Rebuild required: cd $AIRL_ROOT && bash scripts/build-g3.sh (~23 min)"
    echo "All downstream projects (CairLI, airline, AIRL_castle, airl_kafka_cli)"
    echo "will compile against the stale runtime until g3 is rebuilt."
    if [[ "$FAIL_MODE" == "--fail" ]]; then
        exit 1
    fi
else
    echo "g3 binary is current (built: $G3_DATE)"
fi
