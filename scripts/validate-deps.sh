#!/usr/bin/env bash
# Validate ecosystem-deps.json for cycles, missing repos, and missing test scripts
# Usage: validate-deps.sh [--deps-file PATH]
set -euo pipefail

DEPS_FILE="${1:-$HOME/repos/AIRL/ecosystem-deps.json}"
DEPS_FILE="${DEPS_FILE/#\~/$HOME}"

if [[ ! -f "$DEPS_FILE" ]]; then
    echo "Error: $DEPS_FILE not found"; exit 1
fi

REPOS_ROOT=$(jq -r '.repos_root' "$DEPS_FILE")
REPOS_ROOT="${REPOS_ROOT/#\~/$HOME}"

ERRORS=0

echo "Validating $DEPS_FILE"
echo ""

# 1. Check for unknown dependencies
echo "Checking dependency references..."
ALL_PROJECTS=$(jq -r '.projects | keys[]' "$DEPS_FILE")
EXCLUDE=$(jq -r '.exclude[]?' "$DEPS_FILE")

for proj in $ALL_PROJECTS; do
    deps=$(jq -r ".projects[\"$proj\"].depends_on[]?" "$DEPS_FILE")
    for dep in $deps; do
        if ! echo "$ALL_PROJECTS" | grep -qx "$dep"; then
            echo "  ERROR: $proj depends on '$dep' which is not in projects"
            ERRORS=$((ERRORS + 1))
        fi
    done
done

# 2. Cycle detection via Kahn's algorithm
echo "Checking for cycles..."
declare -A IN_DEGREE
for proj in $ALL_PROJECTS; do
    IN_DEGREE[$proj]=0
done
for proj in $ALL_PROJECTS; do
    deps=$(jq -r ".projects[\"$proj\"].depends_on[]?" "$DEPS_FILE")
    for dep in $deps; do
        if [[ -n "${IN_DEGREE[$proj]:-}" ]]; then
            IN_DEGREE[$proj]=$(( ${IN_DEGREE[$proj]} + 1 ))
        fi
    done
done

SORTED=0
TOTAL=$(echo "$ALL_PROJECTS" | wc -w)
REMAINING="$ALL_PROJECTS"

while [[ -n "$REMAINING" ]]; do
    WAVE=""
    for proj in $REMAINING; do
        if [[ ${IN_DEGREE[$proj]} -eq 0 ]]; then
            WAVE="$WAVE $proj"
        fi
    done
    WAVE=$(echo "$WAVE" | xargs)

    if [[ -z "$WAVE" ]]; then
        echo "  ERROR: Cycle detected! Remaining projects: $REMAINING"
        ERRORS=$((ERRORS + 1))
        break
    fi

    SORTED=$(( SORTED + $(echo "$WAVE" | wc -w) ))

    NEW_REMAINING=""
    for proj in $REMAINING; do
        if ! echo " $WAVE " | grep -q " $proj "; then
            NEW_REMAINING="$NEW_REMAINING $proj"
        fi
    done
    REMAINING=$(echo "$NEW_REMAINING" | xargs)

    for proj in $WAVE; do
        for other in $ALL_PROJECTS; do
            deps=$(jq -r ".projects[\"$other\"].depends_on[]?" "$DEPS_FILE")
            if echo "$deps" | grep -qx "$proj"; then
                IN_DEGREE[$other]=$(( ${IN_DEGREE[$other]} - 1 ))
            fi
        done
    done
done

if [[ $SORTED -eq $TOTAL ]]; then
    echo "  OK: No cycles ($TOTAL projects sorted)"
fi

# 3. Check repos exist
echo "Checking repo directories..."
for proj in $ALL_PROJECTS; do
    if echo "$EXCLUDE" | grep -qx "$proj" 2>/dev/null; then
        continue
    fi
    REPO="$REPOS_ROOT/$proj"
    if [[ ! -d "$REPO" ]]; then
        echo "  WARN: $REPO not found"
    fi
done

# 4. Check test_cmd scripts exist
echo "Checking test commands..."
for proj in $ALL_PROJECTS; do
    cmd=$(jq -r ".projects[\"$proj\"].test_cmd // empty" "$DEPS_FILE")
    if [[ -z "$cmd" ]]; then
        echo "  INFO: $proj has no test_cmd (will be skipped in cascade)"
        continue
    fi
    REPO="$REPOS_ROOT/$proj"
    if [[ ! -d "$REPO" ]]; then
        continue
    fi
    # Extract the script path from the command (e.g., "bash test.sh" → "test.sh")
    # Skip system commands (cargo, make, etc.)
    FIRST_WORD=$(echo "$cmd" | awk '{print $1}')
    if [[ "$FIRST_WORD" != "bash" ]]; then
        # System command — check it's in PATH
        if ! command -v "$FIRST_WORD" &>/dev/null; then
            echo "  WARN: $proj test_cmd uses '$FIRST_WORD' which is not in PATH"
        fi
    else
        SCRIPT=$(echo "$cmd" | awk '{print $2}')
        if [[ ! -f "$REPO/$SCRIPT" ]]; then
            echo "  WARN: $proj test_cmd references '$SCRIPT' but $REPO/$SCRIPT not found"
        fi
    fi
done

echo ""
if [[ $ERRORS -gt 0 ]]; then
    echo "FAILED: $ERRORS error(s) found"
    exit 1
else
    echo "PASSED: All checks OK"
    exit 0
fi
