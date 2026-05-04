#!/usr/bin/env bash
# Tests for scripts/airl-mod-verify.sh.
# Uses /tmp scratch only — never touches real ~/repos.
# Usage:  bash scripts/tests/airl-mod-verify.test.sh
# Exits non-zero if any test fails.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$SCRIPT_DIR/airl-mod-verify.sh"
TESTROOT="/tmp/airl-mod-verify-test-$$"

cleanup() { rm -rf "$TESTROOT"; }
trap cleanup EXIT

mkdir -p "$TESTROOT"

# fake AIRL installs at different versions
for v in 0.20.0 0.22.0 0.22.3 0.23.0; do
    mkdir -p "$TESTROOT/airl-$v"
    echo "$v" > "$TESTROOT/airl-$v/VERSION"
done

# fake repos root for `require` lookups
mkdir -p "$TESTROOT/repos-root/AIRL_castle" "$TESTROOT/repos-root/AirSeal"
echo "0.4.5" > "$TESTROOT/repos-root/AIRL_castle/VERSION"
echo "0.3.1" > "$TESTROOT/repos-root/AirSeal/VERSION"

# project under test
PROJ="$TESTROOT/proj"
mkdir -p "$PROJ"
cd "$PROJ"

PASS=0
FAIL=0

run_test() {
    # run_test <label> <expected-exit> <airl-dir-name> <body-of-airl.mod>
    local label="$1" expected="$2" airl_dir_name="$3" body="$4"
    printf '%s\n' "$body" > airl.mod
    set +e
    AIRL_DIR="$TESTROOT/$airl_dir_name" AIRL_REPOS_ROOT="$TESTROOT/repos-root" \
        bash "$SCRIPT" >/tmp/airl-mod-test-out 2>&1
    local got=$?
    set -e
    if [[ "$got" == "$expected" ]]; then
        echo "PASS  [$label] exit=$got"
        PASS=$((PASS + 1))
    else
        echo "FAIL  [$label] expected=$expected got=$got"
        sed 's/^/        /' < /tmp/airl-mod-test-out
        FAIL=$((FAIL + 1))
    fi
}

run_test "happy path with deps" 0 "airl-0.22.0" '
airl 0.22
require (
    AIRL_castle 0.4.5
    AirSeal 0.3.1
)
'

run_test "minimal manifest, no require" 0 "airl-0.22.0" '
airl 0.22
'

run_test "newer minor satisfies floor" 0 "airl-0.23.0" '
airl 0.22
'

run_test "comments and blank lines ignored" 0 "airl-0.22.0" '
# header comment
# another comment

airl 0.22

# trailing comment
'

run_test "exact toolchain pin matches" 0 "airl-0.22.3" '
airl 0.22
toolchain airl0.22.3
'

run_test "floor too high" 1 "airl-0.22.0" '
airl 0.99
'

run_test "installed too old" 1 "airl-0.20.0" '
airl 0.22
'

run_test "toolchain pin mismatch" 1 "airl-0.22.3" '
airl 0.22
toolchain airl0.22.5
'

run_test "dep version mismatch" 1 "airl-0.22.0" '
airl 0.22
require (
    AIRL_castle 9.9.9
)
'

run_test "missing dep VERSION file" 1 "airl-0.22.0" '
airl 0.22
require (
    Nonexistent 1.0.0
)
'

run_test "missing required airl directive" 2 "airl-0.22.0" '
toolchain airl0.22.0
'

run_test "malformed require entry" 2 "airl-0.22.0" '
airl 0.22
require (
    just-one-token-no-version
)
'

run_test "duplicate airl directive" 2 "airl-0.22.0" '
airl 0.22
airl 0.21
'

run_test "unterminated require block" 2 "airl-0.22.0" '
airl 0.22
require (
    AIRL_castle 0.4.5
'

run_test "unrecognized directive" 2 "airl-0.22.0" '
airl 0.22
unknown-directive foo
'

run_test "invalid toolchain syntax" 2 "airl-0.22.0" '
airl 0.22
toolchain 0.22.0
'

# missing airl.mod entirely (delete and run)
rm -f airl.mod
set +e
AIRL_DIR="$TESTROOT/airl-0.22.0" AIRL_REPOS_ROOT="$TESTROOT/repos-root" \
    bash "$SCRIPT" >/tmp/airl-mod-test-out 2>&1
got=$?
set -e
if [[ "$got" == "2" ]]; then
    echo "PASS  [missing airl.mod] exit=$got"
    PASS=$((PASS + 1))
else
    echo "FAIL  [missing airl.mod] expected=2 got=$got"
    sed 's/^/        /' < /tmp/airl-mod-test-out
    FAIL=$((FAIL + 1))
fi

echo
echo "$PASS passed, $FAIL failed"
[[ "$FAIL" == "0" ]]
