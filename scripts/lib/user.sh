#!/usr/bin/env bash
# Resolve AIRL_USER — defaults to Unix username. Sourced by all scripts.
AIRL_USER="${AIRL_USER:-$(whoami)}"
export AIRL_USER

# Arch normalization: Linux x86_64, Linux aarch64, macOS arm64 -> normalized to x86_64 or arm64
_raw_arch="$(uname -m)"
case "$_raw_arch" in
    x86_64)           AIRL_ARCH="x86_64" ;;
    arm64|aarch64)    AIRL_ARCH="arm64"  ;;
    *)                AIRL_ARCH="$_raw_arch" ;;
esac
export AIRL_ARCH

AIRL_HOST="${AIRL_HOST:-$(hostname -s 2>/dev/null || hostname)}"
export AIRL_HOST

# Execute SQL with busy_timeout set via .timeout (no output pollution).
# WAL mode + busy_timeout replaces the old flock-based locking.
db_exec() {
    local db="$1" sql="$2"
    sqlite3 -cmd ".timeout 5000" "$db" "$sql"
}
export -f db_exec

# Backward-compatible alias (some scripts may still reference db_write_exec)
db_write_exec() { db_exec "$@"; }
export -f db_write_exec

# Read-only query with formatting flags (e.g. -header -column).
# Injects busy_timeout so reads don't fail under concurrent writes.
db_query() {
    local flags="$1" db="$2" sql="$3"
    # shellcheck disable=SC2086
    sqlite3 -cmd ".timeout 5000" $flags "$db" "$sql"
}
export -f db_query

# Cross-platform in-place sed (macOS requires an explicit backup extension with -i).
sedi() { sed -i '' "$@" 2>/dev/null || sed -i "$@"; }
export -f sedi

# Extract lines between two section headers (## Start, ## Next) from a markdown file.
# Usage: extract_section <file> <section-header>  (e.g. "## Summary")
extract_section() {
    local file="$1" header="$2"
    awk "/^${header}$/{found=1;next} found && /^## /{exit} found{print}" "$file" | sed '/^$/d'
}
export -f extract_section
