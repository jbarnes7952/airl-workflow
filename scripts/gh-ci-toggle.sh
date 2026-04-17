#!/usr/bin/env bash
# gh-ci-toggle.sh — Enable or disable GitHub Actions CI across the AIRL ecosystem.
#
# Usage:
#   bash scripts/gh-ci-toggle.sh disable    # pause all CI (e.g. out of credits)
#   bash scripts/gh-ci-toggle.sh enable     # resume all CI
#
# Repos and workflows are hardcoded from the ecosystem. Edit WORKFLOWS below
# to add new repos as the ecosystem grows.
set -euo pipefail

ACTION="${1:-}"
if [[ "$ACTION" != "enable" && "$ACTION" != "disable" ]]; then
    echo "Usage: $0 <enable|disable>"
    exit 1
fi

# ── Ecosystem workflow registry ───────────────────────────────────────────────
# Format: "owner/repo:workflow-name"
WORKFLOWS=(
    "minimumbuilds/AIRL:CI"
    "minimumbuilds/AIRL:mynameisairl"
    "minimumbuilds/AIRL:Release"
    "minimumbuilds/AirLog:CI"
    "minimumbuilds/AIRLOS:CI"
    "minimumbuilds/AirMux:CI"
)

# ── Toggle ────────────────────────────────────────────────────────────────────
ERRORS=0
for entry in "${WORKFLOWS[@]}"; do
    REPO="${entry%%:*}"
    WORKFLOW="${entry##*:}"
    # Check current state to avoid erroring on already-toggled workflows
    CURRENT=$(gh workflow list --repo "$REPO" --all 2>/dev/null | awk -v wf="$WORKFLOW" '$1==wf {print $2}')
    DESIRED_STATE="active"
    [[ "$ACTION" == "disable" ]] && DESIRED_STATE="disabled_manually"

    if [[ "$CURRENT" == "$DESIRED_STATE" ]]; then
        printf "  %-12s  %-40s  %s\n" "already" "$WORKFLOW" "$REPO"
    elif gh workflow "$ACTION" "$WORKFLOW" --repo "$REPO" 2>/dev/null; then
        printf "  %-12s  %-40s  %s\n" "$ACTION'd" "$WORKFLOW" "$REPO"
    else
        printf "  %-12s  %-40s  %s\n" "FAILED" "$WORKFLOW" "$REPO" >&2
        ERRORS=$(( ERRORS + 1 ))
    fi
done

echo ""
if [[ "$ERRORS" -eq 0 ]]; then
    echo "All workflows ${ACTION}d successfully."
else
    echo "WARNING: $ERRORS workflow(s) failed to $ACTION." >&2
    exit 1
fi

# ── Verify ────────────────────────────────────────────────────────────────────
echo ""
echo "Current state:"
SEEN_REPOS=()
for entry in "${WORKFLOWS[@]}"; do
    REPO="${entry%%:*}"
    # Print each repo once
    already=0
    for seen in "${SEEN_REPOS[@]:-}"; do [[ "$seen" == "$REPO" ]] && already=1 && break; done
    [[ "$already" -eq 1 ]] && continue
    SEEN_REPOS+=("$REPO")
    gh workflow list --repo "$REPO" --all 2>/dev/null | awk -v repo="$REPO" '{printf "  %-40s  %s\n", repo": "$1, $2}'
done
