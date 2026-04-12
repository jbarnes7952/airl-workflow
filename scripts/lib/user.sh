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

# Cross-platform advisory lock for DB writes.
# Uses flock if available (Linux, macOS with brew install util-linux).
# Falls back to mkdir spin-lock (atomic on all POSIX filesystems including NFS).
db_write_exec() {
    local db="$1" sql="$2"
    local lock
    lock="$(dirname "$db")/dispatch.lock"
    if command -v flock >/dev/null 2>&1; then
        ( flock --exclusive 9; sqlite3 "$db" "$sql" ) 9>"$lock"
    else
        local lock_dir="${lock}.lck"
        while ! mkdir "$lock_dir" 2>/dev/null; do sleep 0.05; done
        sqlite3 "$db" "$sql"
        rmdir "$lock_dir"
    fi
}
export -f db_write_exec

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
