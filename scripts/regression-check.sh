#!/usr/bin/env bash
# Post-merge regression check across downstream repos
# Usage: regression-check.sh <merged-project> [--fix-only]
#
# After a merge to a project, runs test suites of all downstream dependents.
# Called by Merger or Supervisor after a successful merge.
#
# --fix-only: Only check direct dependents (skip transitive)
#
# Dependency graph:
#   AIRL → CairLI, airline, AIRL_castle, airl_kafka_cli
#   CairLI → airl_kafka_cli
#   AIRL_castle → airl_kafka_cli
#   airline → (none currently)
#   airl_kafka_cli → (none currently)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"

if [[ $# -lt 1 ]]; then
    echo "Usage: regression-check.sh <merged-project> [--fix-only]"
    echo "  merged-project: Project that was just merged (AIRL, CairLI, etc.)"
    echo "  --fix-only:     Only check direct dependents"
    exit 1
fi

MERGED="$1"
FIX_ONLY="${2:-}"

# Define dependency graph: project → direct dependents
declare -A DEPENDENTS
DEPENDENTS[AIRL]="CairLI airline AIRL_castle airl_kafka_cli AirTraffic"
DEPENDENTS[CairLI]="airl_kafka_cli"
DEPENDENTS[AIRL_castle]="airl_kafka_cli"
DEPENDENTS[airline]=""
DEPENDENTS[airl_kafka_cli]=""
DEPENDENTS[AirTraffic]=""

# Resolve dependents
DIRECT="${DEPENDENTS[$MERGED]:-}"
if [[ -z "$DIRECT" ]]; then
    echo "No downstream dependents for $MERGED. Regression check skipped."
    exit 0
fi

# For transitive deps, collect the full closure
if [[ "$FIX_ONLY" == "--fix-only" ]]; then
    TARGETS="$DIRECT"
else
    # BFS to find transitive dependents
    SEEN=""
    QUEUE="$DIRECT"
    while [[ -n "$QUEUE" ]]; do
        NEXT_QUEUE=""
        for dep in $QUEUE; do
            if ! echo "$SEEN" | grep -qw "$dep" 2>/dev/null; then
                SEEN="$SEEN $dep"
                NEXT_QUEUE="$NEXT_QUEUE ${DEPENDENTS[$dep]:-}"
            fi
        done
        QUEUE="$NEXT_QUEUE"
    done
    TARGETS="$SEEN"
fi

echo "=== Regression Check: $MERGED merged ==="
echo "Testing dependents:$TARGETS"
echo ""

G3="$HOME/repos/AIRL/g3"
PASS=0
FAIL=0
FAILED_PROJECTS=""

# Per-project test commands
run_tests() {
    local project="$1"
    local repo="$HOME/repos/$project"

    if [[ ! -d "$repo" ]]; then
        echo "  SKIP: $repo not found"
        return 2
    fi

    echo "  Testing $project..."

    case "$project" in
        CairLI)
            # CairLI uses test.sh
            if [[ -x "$repo/test.sh" ]]; then
                (cd "$repo" && bash test.sh) > /tmp/regression-$project.log 2>&1
            else
                echo "  SKIP: No test.sh found"
                return 2
            fi
            ;;
        airline)
            # airline uses g3 to compile and run tests
            if [[ -f "$repo/run-tests.sh" ]]; then
                (cd "$repo" && bash run-tests.sh) > /tmp/regression-$project.log 2>&1
            elif [[ -f "$repo/test.sh" ]]; then
                (cd "$repo" && bash test.sh) > /tmp/regression-$project.log 2>&1
            else
                # Try compiling main entry point as a smoke test
                if [[ -x "$G3" ]] && ls "$repo"/*.airl > /dev/null 2>&1; then
                    (cd "$repo" && "$G3" -- airline.airl -o /tmp/airline_test 2>&1) > /tmp/regression-$project.log 2>&1
                else
                    echo "  SKIP: No test runner found"
                    return 2
                fi
            fi
            ;;
        AIRL_castle)
            # AIRL_castle uses cargo test or its own test harness
            if [[ -f "$repo/test.sh" ]]; then
                (cd "$repo" && bash test.sh) > /tmp/regression-$project.log 2>&1
            elif [[ -f "$repo/run-tests.sh" ]]; then
                (cd "$repo" && bash run-tests.sh) > /tmp/regression-$project.log 2>&1
            else
                echo "  SKIP: No test runner found"
                return 2
            fi
            ;;
        airl_kafka_cli)
            # airl_kafka_cli uses run-tests.sh
            if [[ -f "$repo/run-tests.sh" ]]; then
                (cd "$repo" && bash run-tests.sh) > /tmp/regression-$project.log 2>&1
            elif [[ -f "$repo/test.sh" ]]; then
                (cd "$repo" && bash test.sh) > /tmp/regression-$project.log 2>&1
            else
                echo "  SKIP: No test runner found"
                return 2
            fi
            ;;
        AirTraffic)
            if [[ -f "$repo/tests/test.sh" ]]; then
                (cd "$repo" && bash tests/test.sh) > /tmp/regression-$project.log 2>&1
            else
                echo "  SKIP: No test runner found"
                return 2
            fi
            ;;
        *)
            echo "  SKIP: Unknown project $project"
            return 2
            ;;
    esac
}

for project in $TARGETS; do
    if run_tests "$project"; then
        echo "  PASS: $project"
        PASS=$((PASS + 1))
    else
        RC=$?
        if [[ $RC -eq 2 ]]; then
            # Skipped
            continue
        fi
        echo "  FAIL: $project (see /tmp/regression-$project.log)"
        FAIL=$((FAIL + 1))
        FAILED_PROJECTS="$FAILED_PROJECTS $project"
    fi
done

echo ""
echo "=== Regression Results ==="
echo "Trigger:  $MERGED merged to main"
echo "Passed:   $PASS"
echo "Failed:   $FAIL"

if [[ $FAIL -gt 0 ]]; then
    echo "Failed:  $FAILED_PROJECTS"
    echo ""
    echo "ACTION REQUIRED: Downstream regressions detected."
    echo "Supervisor should:"
    echo "  1. Review failure logs in /tmp/regression-*.log"
    echo "  2. Determine if the AIRL merge caused the regression"
    echo "  3. Either revert the merge or create issues for affected projects"

    # Record regression in escalations table
    for project in $FAILED_PROJECTS; do
        YEAR=$(date +%Y)
        ESC_DIR="$ROOT_DIR/artifacts/escalations"
        mkdir -p "$ESC_DIR"
        EXISTING=$(find "$ESC_DIR" -maxdepth 1 -name "ESC-${YEAR}-*.md" 2>/dev/null | wc -l)
        NEXT_ID=$((EXISTING + 1))
        REPORT_ID=$(printf "ESC-%s-%03d" "$YEAR" "$NEXT_ID")

        sqlite3 "$DB" "INSERT INTO escalations (report_id, submission_type, worker_id, issue_ref, reason, recommended_action) VALUES ('$REPORT_ID', 'code_change', 'regression-check', 'regression-$MERGED-$project', 'cross_repo', 'user_decision');" 2>/dev/null || true

        cat > "$ESC_DIR/$REPORT_ID.md" << EOF
# Regression Report: $REPORT_ID

| Field | Value |
|-------|-------|
| report_id | $REPORT_ID |
| trigger | $MERGED merged to main |
| affected_project | $project |
| detected_at | $(date -Iseconds) |

## Details

After merging changes to **$MERGED**, the test suite for **$project** failed.
See /tmp/regression-$project.log for details.

## Recommended Action

Review the failure and determine whether to revert the $MERGED merge or
create a fix issue for $project.
EOF
    done

    exit 1
fi

exit 0
