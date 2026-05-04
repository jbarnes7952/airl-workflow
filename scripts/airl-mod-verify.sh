#!/usr/bin/env bash
# airl-mod-verify.sh — validate an `airl.mod` against the installed AIRL.
#
# Usage:
#   airl-mod-verify.sh [PATH_TO_airl.mod]
#
#   With no arg, looks for ./airl.mod in the current directory.
#
# Environment:
#   AIRL_DIR          Path to installed AIRL checkout. Default: ~/repos/AIRL
#                     The file $AIRL_DIR/VERSION is read for the installed
#                     compiler version.
#   AIRL_REPOS_ROOT   Path under which dependency repos live. Default: ~/repos
#                     Used to resolve `require` entries — the file
#                     $AIRL_REPOS_ROOT/<dep>/VERSION is read for each.
#
# Exit codes:
#   0  all constraints satisfied
#   1  constraint violation (printed to stderr)
#   2  usage error / file missing / malformed input
#
# See airl-workflow/docs/airl-mod-spec.md for the file format.
set -euo pipefail

# --- args / defaults --------------------------------------------------------
MOD_PATH="${1:-airl.mod}"
AIRL_DIR="${AIRL_DIR:-$HOME/repos/AIRL}"
AIRL_REPOS_ROOT="${AIRL_REPOS_ROOT:-$HOME/repos}"

err() { echo "airl-mod-verify: error: $*" >&2; }
die() { err "$1"; exit "${2:-1}"; }

[[ -f "$MOD_PATH" ]] || die "no such file: $MOD_PATH" 2

# --- read installed AIRL version --------------------------------------------
AIRL_VERSION_FILE="$AIRL_DIR/VERSION"
[[ -f "$AIRL_VERSION_FILE" ]] || die "installed AIRL VERSION file not found at $AIRL_VERSION_FILE (set AIRL_DIR)" 2

INSTALLED_AIRL=$(tr -d '[:space:]' < "$AIRL_VERSION_FILE")
[[ -n "$INSTALLED_AIRL" ]] || die "installed AIRL VERSION file is empty: $AIRL_VERSION_FILE" 2

# --- parsers ----------------------------------------------------------------
# split "M.m.p" or "M.m" into the global vars _MAJ _MIN _PAT (PAT may be empty).
parse_semver() {
    local v="$1"
    if [[ "$v" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
        _MAJ="${BASH_REMATCH[1]}"; _MIN="${BASH_REMATCH[2]}"; _PAT="${BASH_REMATCH[3]}"
    elif [[ "$v" =~ ^([0-9]+)\.([0-9]+)$ ]]; then
        _MAJ="${BASH_REMATCH[1]}"; _MIN="${BASH_REMATCH[2]}"; _PAT=""
    else
        return 1
    fi
}

# returns 0 if "$1" >= "$2" comparing only major.minor.
ge_major_minor() {
    local a="$1" b="$2" amaj amin bmaj bmin
    parse_semver "$a" || return 2
    amaj="$_MAJ"; amin="$_MIN"
    parse_semver "$b" || return 2
    bmaj="$_MAJ"; bmin="$_MIN"
    if (( amaj > bmaj )); then return 0; fi
    if (( amaj < bmaj )); then return 1; fi
    if (( amin >= bmin )); then return 0; fi
    return 1
}

# --- parse airl.mod ---------------------------------------------------------
AIRL_FLOOR=""
TOOLCHAIN_PIN=""
REQUIRE_NAMES=()
REQUIRE_VERS=()

in_require=0
lineno=0
while IFS= read -r raw || [[ -n "$raw" ]]; do
    lineno=$((lineno + 1))
    # strip trailing CR (Windows-edited files), trim leading/trailing whitespace
    line="${raw%$'\r'}"
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"

    # skip blank and comment lines
    [[ -z "$line" || "$line" == \#* ]] && continue

    if (( in_require )); then
        if [[ "$line" == ")" ]]; then
            in_require=0
            continue
        fi
        # `<name> <version>`
        if [[ "$line" =~ ^([A-Za-z0-9_./-]+)[[:space:]]+([0-9A-Za-z.+-]+)$ ]]; then
            REQUIRE_NAMES+=("${BASH_REMATCH[1]}")
            REQUIRE_VERS+=("${BASH_REMATCH[2]}")
            continue
        fi
        die "$MOD_PATH:$lineno: malformed require entry: $line" 2
    fi

    case "$line" in
        airl\ *)
            v="${line#airl }"
            v="${v#"${v%%[![:space:]]*}"}"
            [[ -z "$AIRL_FLOOR" ]] || die "$MOD_PATH:$lineno: duplicate 'airl' directive" 2
            parse_semver "$v" || die "$MOD_PATH:$lineno: invalid version on 'airl' directive: $v" 2
            AIRL_FLOOR="$v"
            ;;
        toolchain\ *)
            v="${line#toolchain }"
            v="${v#"${v%%[![:space:]]*}"}"
            [[ -z "$TOOLCHAIN_PIN" ]] || die "$MOD_PATH:$lineno: duplicate 'toolchain' directive" 2
            if [[ "$v" =~ ^airl([0-9]+\.[0-9]+\.[0-9]+)$ ]]; then
                TOOLCHAIN_PIN="${BASH_REMATCH[1]}"
            else
                die "$MOD_PATH:$lineno: 'toolchain' must be of the form 'airl<M.m.p>': $v" 2
            fi
            ;;
        "require ("*|"require("*)
            # allow `require (` and `require(` on the line opening the block
            in_require=1
            ;;
        *)
            die "$MOD_PATH:$lineno: unrecognized directive: $line" 2
            ;;
    esac
done < "$MOD_PATH"

(( in_require == 0 )) || die "$MOD_PATH: unterminated 'require (' block" 2
[[ -n "$AIRL_FLOOR" ]] || die "$MOD_PATH: missing required 'airl <major.minor>' directive" 2

# --- enforce constraints ----------------------------------------------------
fail=0

# 1. installed AIRL >= floor (major.minor)
if ! ge_major_minor "$INSTALLED_AIRL" "$AIRL_FLOOR"; then
    err "installed AIRL $INSTALLED_AIRL < required airl $AIRL_FLOOR (in $MOD_PATH)"
    fail=1
fi

# 2. toolchain pin (exact M.m.p)
if [[ -n "$TOOLCHAIN_PIN" && "$INSTALLED_AIRL" != "$TOOLCHAIN_PIN" ]]; then
    err "installed AIRL $INSTALLED_AIRL does not match required toolchain airl$TOOLCHAIN_PIN (in $MOD_PATH)"
    fail=1
fi

# 3. require entries
for i in "${!REQUIRE_NAMES[@]}"; do
    name="${REQUIRE_NAMES[$i]}"
    want="${REQUIRE_VERS[$i]}"
    dep_ver_file="$AIRL_REPOS_ROOT/$name/VERSION"
    if [[ ! -f "$dep_ver_file" ]]; then
        err "dependency '$name' VERSION file not found at $dep_ver_file"
        fail=1
        continue
    fi
    have=$(tr -d '[:space:]' < "$dep_ver_file")
    if [[ "$have" != "$want" ]]; then
        err "dependency '$name' has version '$have' but $MOD_PATH requires '$want'"
        fail=1
    fi
done

if (( fail )); then
    exit 1
fi

# --- success summary --------------------------------------------------------
summary="airl-mod-verify: ok — installed AIRL $INSTALLED_AIRL satisfies airl $AIRL_FLOOR"
[[ -n "$TOOLCHAIN_PIN" ]] && summary="$summary, toolchain airl$TOOLCHAIN_PIN"
if (( ${#REQUIRE_NAMES[@]} > 0 )); then
    summary="$summary, ${#REQUIRE_NAMES[@]} dep(s) ok"
fi
echo "$summary"
