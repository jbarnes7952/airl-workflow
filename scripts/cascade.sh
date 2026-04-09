#!/usr/bin/env bash
# DAG-ordered cascading rebuild/retest for the AIRL ecosystem
# Usage: cascade.sh <trigger-project> [options]
#
# After a project is merged/rebuilt, tests all downstream dependents in
# topological (wave-parallel) order. Dependencies are read from
# ecosystem-deps.json at runtime — no hardcoded project lists.
#
# Options:
#   --direct-only     Only test direct dependents (skip transitive)
#   --dry-run         Show execution plan without running tests
#   --parallel N      Max concurrent jobs per wave (default: 4)
#   --deps-file PATH  Override ecosystem-deps.json location
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

# Defaults
DEPS_FILE="$HOME/repos/AIRL/ecosystem-deps.json"
DRY_RUN=false
DIRECT_ONLY=false
MAX_PARALLEL=4
TRIGGER=""

# Parse args
while [[ $# -gt 0 ]]; do
    case "$1" in
        --direct-only) DIRECT_ONLY=true; shift ;;
        --dry-run)     DRY_RUN=true; shift ;;
        --parallel)    MAX_PARALLEL="$2"; shift 2 ;;
        --deps-file)   DEPS_FILE="$2"; shift 2 ;;
        -*)            echo "Unknown option: $1"; exit 1 ;;
        *)             TRIGGER="$1"; shift ;;
    esac
done

if [[ -z "$TRIGGER" ]]; then
    echo "Usage: cascade.sh <trigger-project> [--direct-only] [--dry-run] [--parallel N] [--deps-file PATH]"
    exit 1
fi

# Expand ~ in DEPS_FILE
DEPS_FILE="${DEPS_FILE/#\~/$HOME}"

if [[ ! -f "$DEPS_FILE" ]]; then
    echo "Error: Deps file not found at $DEPS_FILE"
    exit 1
fi

if ! command -v jq &>/dev/null; then
    echo "Error: jq is required. Install with: sudo apt install jq"
    exit 1
fi

REPOS_ROOT=$(jq -r '.repos_root' "$DEPS_FILE")
REPOS_ROOT="${REPOS_ROOT/#\~/$HOME}"

# Validate trigger project exists in deps
if ! jq -e ".projects[\"$TRIGGER\"]" "$DEPS_FILE" >/dev/null 2>&1; then
    echo "Error: '$TRIGGER' not found in $DEPS_FILE"
    echo "Known projects: $(jq -r '.projects | keys | join(", ")' "$DEPS_FILE")"
    exit 1
fi

# ─── Build reverse graph ───────────────────────────────────────────────
# For each project, compute who depends on it (its dependents)
declare -A DEPENDENTS  # project → space-separated list of dependents
declare -A TEST_CMD    # project → test command (or empty)
declare -A STATUS      # project → PASS|FAIL|SKIP|BLOCKED|PENDING

ALL_PROJECTS=$(jq -r '.projects | keys[]' "$DEPS_FILE")

for proj in $ALL_PROJECTS; do
    DEPENDENTS[$proj]=""
    TEST_CMD[$proj]=$(jq -r ".projects[\"$proj\"].test_cmd // empty" "$DEPS_FILE")
    STATUS[$proj]="PENDING"
done

# Build reverse edges
for proj in $ALL_PROJECTS; do
    deps=$(jq -r ".projects[\"$proj\"].depends_on[]?" "$DEPS_FILE")
    for dep in $deps; do
        DEPENDENTS[$dep]="${DEPENDENTS[$dep]} $proj"
    done
done

# ─── BFS: compute affected set ────────────────────────────────────────
declare -A AFFECTED
QUEUE="${DEPENDENTS[$TRIGGER]:-}"

if [[ -z "$QUEUE" ]]; then
    echo "No downstream dependents for $TRIGGER. Cascade complete."
    exit 0
fi

# The trigger itself is assumed to have already passed
STATUS[$TRIGGER]="PASS"

while [[ -n "$QUEUE" ]]; do
    NEXT_QUEUE=""
    for proj in $QUEUE; do
        if [[ -z "${AFFECTED[$proj]:-}" ]]; then
            AFFECTED[$proj]=1
            if [[ "$DIRECT_ONLY" != "true" ]]; then
                NEXT_QUEUE="$NEXT_QUEUE ${DEPENDENTS[$proj]:-}"
            fi
        fi
    done
    QUEUE="$NEXT_QUEUE"
done

AFFECTED_LIST="${!AFFECTED[*]}"
if [[ -z "$AFFECTED_LIST" ]]; then
    echo "No downstream dependents for $TRIGGER. Cascade complete."
    exit 0
fi

# ─── Kahn's algorithm: topological sort into waves ─────────────────────
# Compute in-degree for each affected project (only counting edges within affected set)
declare -A IN_DEGREE

for proj in $AFFECTED_LIST; do
    IN_DEGREE[$proj]=0
done

for proj in $AFFECTED_LIST; do
    deps=$(jq -r ".projects[\"$proj\"].depends_on[]?" "$DEPS_FILE")
    for dep in $deps; do
        # Only count edges where the dependency is also in the affected set OR is the trigger
        if [[ -n "${AFFECTED[$dep]:-}" || "$dep" == "$TRIGGER" ]]; then
            if [[ -n "${AFFECTED[$proj]:-}" ]]; then
                IN_DEGREE[$proj]=$(( ${IN_DEGREE[$proj]} + 1 ))
            fi
        fi
    done
done

# Subtract 1 for each dependency that is the trigger (already passed) or not in affected set
for proj in $AFFECTED_LIST; do
    deps=$(jq -r ".projects[\"$proj\"].depends_on[]?" "$DEPS_FILE")
    for dep in $deps; do
        if [[ -z "${AFFECTED[$dep]:-}" ]]; then
            # Dependency is outside affected set (trigger or unaffected) — already satisfied
            IN_DEGREE[$proj]=$(( ${IN_DEGREE[$proj]} - 1 ))
        fi
    done
done

# Fix negative in-degrees (all deps outside affected set)
for proj in $AFFECTED_LIST; do
    if [[ ${IN_DEGREE[$proj]} -lt 0 ]]; then
        IN_DEGREE[$proj]=0
    fi
done

# Build waves
WAVES=()
WAVE_NUM=0
REMAINING="$AFFECTED_LIST"

while [[ -n "$REMAINING" ]]; do
    # Find all nodes with in-degree 0
    WAVE=""
    for proj in $REMAINING; do
        if [[ ${IN_DEGREE[$proj]} -eq 0 ]]; then
            WAVE="$WAVE $proj"
        fi
    done

    WAVE=$(echo "$WAVE" | xargs)  # trim

    if [[ -z "$WAVE" ]]; then
        echo "ERROR: Cycle detected in dependency graph! Remaining: $REMAINING"
        echo "Run scripts/validate-deps.sh for details."
        exit 1
    fi

    WAVES[$WAVE_NUM]="$WAVE"
    WAVE_NUM=$((WAVE_NUM + 1))

    # Remove wave nodes and decrement in-degrees of their dependents
    NEW_REMAINING=""
    for proj in $REMAINING; do
        if ! echo " $WAVE " | grep -q " $proj "; then
            NEW_REMAINING="$NEW_REMAINING $proj"
        fi
    done
    REMAINING=$(echo "$NEW_REMAINING" | xargs)

    for proj in $WAVE; do
        for dep in ${DEPENDENTS[$proj]:-}; do
            if [[ -n "${IN_DEGREE[$dep]:-}" ]]; then
                IN_DEGREE[$dep]=$(( ${IN_DEGREE[$dep]} - 1 ))
            fi
        done
    done
done

# ─── Print execution plan ─────────────────────────────────────────────
echo "=== Cascade: $TRIGGER ==="
echo "Affected: ${!AFFECTED[*]}"
echo "Waves:    $WAVE_NUM"
echo ""

for (( w=0; w<WAVE_NUM; w++ )); do
    echo "  Wave $((w+1)): ${WAVES[$w]}"
done
echo ""

if [[ "$DRY_RUN" == "true" ]]; then
    echo "(dry run — no tests executed)"
    exit 0
fi

# ─── Execute waves ────────────────────────────────────────────────────
PASS=0
FAIL=0
SKIP=0
BLOCKED=0
FAILED_PROJECTS=""

for (( w=0; w<WAVE_NUM; w++ )); do
    echo "── Wave $((w+1)) ──────────────────────────────────────"
    WAVE="${WAVES[$w]}"

    declare -A PIDS
    RUNNING=0

    for proj in $WAVE; do
        # Check if any dependency failed/blocked
        deps=$(jq -r ".projects[\"$proj\"].depends_on[]?" "$DEPS_FILE")
        dep_blocked=false
        for dep in $deps; do
            if [[ "${STATUS[$dep]:-PASS}" == "FAIL" || "${STATUS[$dep]:-PASS}" == "BLOCKED" ]]; then
                dep_blocked=true
                break
            fi
        done

        if [[ "$dep_blocked" == "true" ]]; then
            echo "  BLOCKED: $proj (dependency failed)"
            STATUS[$proj]="BLOCKED"
            BLOCKED=$((BLOCKED + 1))
            continue
        fi

        # Check if test_cmd exists
        if [[ -z "${TEST_CMD[$proj]}" ]]; then
            echo "  SKIP:    $proj (no test_cmd)"
            STATUS[$proj]="SKIP"
            SKIP=$((SKIP + 1))
            continue
        fi

        # Check if repo exists
        REPO_DIR="$REPOS_ROOT/$proj"
        if [[ ! -d "$REPO_DIR" ]]; then
            echo "  SKIP:    $proj (repo not found at $REPO_DIR)"
            STATUS[$proj]="SKIP"
            SKIP=$((SKIP + 1))
            continue
        fi

        # Throttle parallel jobs
        while [[ $RUNNING -ge $MAX_PARALLEL ]]; do
            wait -n 2>/dev/null || true
            # Recount running
            RUNNING=0
            for pid in "${!PIDS[@]}"; do
                if kill -0 "$pid" 2>/dev/null; then
                    RUNNING=$((RUNNING + 1))
                fi
            done
        done

        # Launch test in background
        LOG="/tmp/cascade-$proj.log"
        echo "  TESTING: $proj (${TEST_CMD[$proj]})"
        (cd "$REPO_DIR" && eval "${TEST_CMD[$proj]}") > "$LOG" 2>&1 &
        PIDS[$!]="$proj"
        RUNNING=$((RUNNING + 1))
    done

    # Wait for all jobs in this wave
    for pid in "${!PIDS[@]}"; do
        proj="${PIDS[$pid]}"
        if wait "$pid" 2>/dev/null; then
            echo "  PASS:    $proj"
            STATUS[$proj]="PASS"
            PASS=$((PASS + 1))
        else
            echo "  FAIL:    $proj (see /tmp/cascade-$proj.log)"
            STATUS[$proj]="FAIL"
            FAIL=$((FAIL + 1))
            FAILED_PROJECTS="$FAILED_PROJECTS $proj"
        fi
    done

    unset PIDS
    echo ""
done

# ─── Summary ──────────────────────────────────────────────────────────
echo "=== Cascade Results ==="
echo "Trigger:  $TRIGGER"
echo "Passed:   $PASS"
echo "Failed:   $FAIL"
echo "Skipped:  $SKIP"
echo "Blocked:  $BLOCKED"

if [[ $FAIL -gt 0 ]]; then
    echo "Failed:  $FAILED_PROJECTS"
    echo ""

    # Record escalations
    for proj in $FAILED_PROJECTS; do
        YEAR=$(date +%Y)
        ESC_DIR="$ROOT_DIR/artifacts/escalations"
        mkdir -p "$ESC_DIR"
        NEXT_ID=$(sqlite3 "$DB" "UPDATE id_sequences SET next_value=next_value+1 WHERE sequence_name='ESC' AND user_id='$AIRL_USER' RETURNING next_value;" 2>/dev/null || echo "1")
        REPORT_ID=$(printf "ESC-%s-%s-%03d" "$AIRL_USER" "$YEAR" "$NEXT_ID")

        sqlite3 "$DB" "INSERT INTO escalations (report_id, submission_type, worker_id, issue_ref, reason, recommended_action, user_id) VALUES ('$REPORT_ID', 'code_change', 'cascade', 'cascade-$TRIGGER-$proj', 'cross_repo', 'user_decision', '$AIRL_USER');" 2>/dev/null || true

        cat > "$ESC_DIR/$REPORT_ID.md" << EOF
# Cascade Failure: $REPORT_ID

| Field | Value |
|-------|-------|
| report_id | $REPORT_ID |
| trigger | $TRIGGER merged/rebuilt |
| affected_project | $proj |
| detected_at | $(date -Iseconds) |

## Details

After changes to **$TRIGGER**, the test suite for **$proj** failed.
See /tmp/cascade-$proj.log for details.

## Recommended Action

Review the failure and determine whether to revert the $TRIGGER change or
create a fix issue for $proj.
EOF
    done

    bash "$SCRIPT_DIR/audit-log.sh" "cascade" "regression-fail" "$TRIGGER" "Failed:$FAILED_PROJECTS" 2>/dev/null || true
    exit 1
fi

bash "$SCRIPT_DIR/audit-log.sh" "cascade" "regression-pass" "$TRIGGER" "All $PASS dependents passed ($SKIP skipped, $BLOCKED blocked)" 2>/dev/null || true
exit 0
