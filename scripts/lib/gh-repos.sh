#!/usr/bin/env bash
# gh-repos.sh — All AIRL ecosystem repos watched for GitHub issue intake.
# Sourced by gh-poll.sh and gh-triage.sh.
#
# Format: "PROJECT:gh-org/repo-name"
# PROJECT must match the name used in dispatch.sh (e.g. AIRL, CairLI, airline).
# Priority overrides per project: AIRL gets 10 (highest), all others default to 50.
#
# No configuration needed — org is minimumbuilds, actor is the authenticated gh user.

GH_ORG="minimumbuilds"

# Authenticated GitHub actor — used for audit attribution, not routing.
# Cached to avoid an API call every time this file is sourced.
_GH_ACTOR_CACHE="/tmp/.gh-actor-${UID:-$(id -u)}"
if [[ -z "${GH_ACTOR:-}" ]]; then
    if [[ -f "$_GH_ACTOR_CACHE" && -s "$_GH_ACTOR_CACHE" \
          && $(( $(date +%s) - $(stat -c %Y "$_GH_ACTOR_CACHE" 2>/dev/null || echo 0) )) -lt 3600 ]]; then
        GH_ACTOR=$(<"$_GH_ACTOR_CACHE")
    else
        GH_ACTOR=$(timeout 10 gh api user --jq '.login' 2>/dev/null || whoami)
        echo "$GH_ACTOR" > "$_GH_ACTOR_CACHE" 2>/dev/null || true
    fi
fi

GH_ECOSYSTEM_REPOS=(
    "AIRL:${GH_ORG}/AIRL"
    "CairLI:${GH_ORG}/CairLI"
    "airline:${GH_ORG}/airline"
    "AIRL_castle:${GH_ORG}/AIRL_castle"
    "airl_kafka_cli:${GH_ORG}/airl_kafka_cli"
    "AirTraffic:${GH_ORG}/AirTraffic"
    "AirLog:${GH_ORG}/AirLog"
    "AIReqL:${GH_ORG}/AIReqL"
    "airtools:${GH_ORG}/airtools"
    "AIRLchart:${GH_ORG}/AIRLchart"
    "AIRL_bench:${GH_ORG}/AIRL_bench"
    "kafka_sdk_bench:${GH_ORG}/kafka_sdk_bench"
    "AIRLOS:${GH_ORG}/AIRLOS"
    "canopy:${GH_ORG}/canopy"
    "AirMux:${GH_ORG}/AirMux"
    "AirSQL:${GH_ORG}/AirSQL"
    "AirPalace:${GH_ORG}/AirPalace"
    "AirVault:${GH_ORG}/AirVault"
)

# Priority overrides per project (default 50 if not listed)
declare -A GH_PRIORITY
GH_PRIORITY["AIRL"]=10
