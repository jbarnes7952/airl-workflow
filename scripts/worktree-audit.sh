#!/usr/bin/env bash
# Audit unmerged worktrees across all registered repos.
# Usage: worktree-audit.sh [--fail-if-stale]
#
# Prints a table of unmerged branches with age and commit count.
# With --fail-if-stale: exits 1 if any unmerged worktrees are found (for use as a dispatch gate).

set -euo pipefail

FAIL_IF_STALE=0
if [[ "${1:-}" == "--fail-if-stale" ]]; then
    FAIL_IF_STALE=1
fi

REPOS=(
    AIRL CairLI airline AIRL_castle airl_kafka_cli AirTraffic
    AIRLOS airshell AirLock canopy airtest
    AIReqL AIRLchart airlDelivery airlhttp airtools
)

STALE_COUNT=0
FOUND_ANY=0

for repo in "${REPOS[@]}"; do
    REPO_PATH="$HOME/repos/$repo"
    [[ -d "$REPO_PATH/.git" ]] || continue

    # Get all non-main worktrees
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue

        wt_path=$(echo "$line" | awk '{print $1}')
        commit=$(echo "$line" | awk '{print $2}')
        branch=$(echo "$line" | grep -oP '\[.*?\]' | tr -d '[]')

        [[ -z "$branch" ]] && continue

        # Check if merged into main
        if git -C "$REPO_PATH" merge-base --is-ancestor "$branch" main &>/dev/null 2>&1; then
            status="merged"
        else
            status="UNMERGED"
            STALE_COUNT=$((STALE_COUNT + 1))
        fi

        # Count commits ahead
        ahead=$(git -C "$REPO_PATH" log "$branch" --not main --oneline 2>/dev/null | wc -l | tr -d ' ')

        # Age of tip commit
        age=$(git -C "$REPO_PATH" log "$branch" -1 --format="%ar" 2>/dev/null)

        if [[ "$status" == "UNMERGED" ]]; then
            FOUND_ANY=1
            printf "%-16s  %-40s  %2d ahead  %s\n" "$repo" "$branch" "$ahead" "$age"
        fi

    done < <(git -C "$REPO_PATH" worktree list 2>/dev/null | tail -n +2)
done

if [[ $FOUND_ANY -eq 0 ]]; then
    echo "All worktrees merged — workspace is clean."
fi

if [[ $FAIL_IF_STALE -eq 1 && $STALE_COUNT -gt 0 ]]; then
    echo ""
    echo "Error: $STALE_COUNT unmerged worktree(s) found. Merge before dispatching new work." >&2
    exit 1
fi

exit 0
