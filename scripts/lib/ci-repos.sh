#!/usr/bin/env bash
# ci-repos.sh — Watched GitHub repos for CI failure detection.
# Sourced by ci-watch.sh.
#
# Format: "PROJECT:gh-owner/repo-name"
# PROJECT must match the name used in dispatch.sh (e.g. AIRL, AirLog, AirMux).
# Priority: AIRL gets 10 (highest), all others default to 50.

# Derive GitHub owner from the AIRL repo remote at runtime so this file
# works across forks without hardcoding a username.
_GH_OWNER=$(cd ~/repos/AIRL 2>/dev/null && git remote get-url origin 2>/dev/null \
    | sed 's|.*github\.com[:/]\([^/]*\)/.*|\1|' || echo "")

if [[ -z "$_GH_OWNER" ]]; then
    # Fallback: authenticated gh user's org, then hardcoded org
    _GH_OWNER=$(gh api user --jq '.login' 2>/dev/null || echo "minimumbuilds")
fi

CI_WATCHED_REPOS=(
    "AIRL:${_GH_OWNER}/AIRL"
    "AIRLOS:${_GH_OWNER}/AIRLOS"
    "CairLI:${_GH_OWNER}/CairLI"
    "airline:${_GH_OWNER}/airline"
    "AIRL_castle:${_GH_OWNER}/AIRL_castle"
    "airl_kafka_cli:${_GH_OWNER}/airl_kafka_cli"
    "AirTraffic:${_GH_OWNER}/AirTraffic"
    "AirLog:${_GH_OWNER}/AirLog"
    "AIReqL:${_GH_OWNER}/AIReqL"
    "airtools:${_GH_OWNER}/airtools"
    "AIRLchart:${_GH_OWNER}/AIRLchart"
    "AIRL_bench:${_GH_OWNER}/AIRL_bench"
    "kafka_sdk_bench:${_GH_OWNER}/kafka_sdk_bench"
    "canopy:${_GH_OWNER}/canopy"
    "AirMux:${_GH_OWNER}/AirMux"
    "AirDB:${_GH_OWNER}/AirDB"
    "AirGate:${_GH_OWNER}/AirGate"
    "airlDelivery:${_GH_OWNER}/airlDelivery"
    "airlhttp:${_GH_OWNER}/airlhttp"
    "AirLock:${_GH_OWNER}/AirLock"
    "AirParse:${_GH_OWNER}/AirParse"
    "AirSQL:${_GH_OWNER}/AirSQL"
    "airtest:${_GH_OWNER}/airtest"
    "AirVault:${_GH_OWNER}/AirVault"
    "AirWire:${_GH_OWNER}/AirWire"
    "airnexus:${_GH_OWNER}/airnexus"
    "AirPalace:${_GH_OWNER}/AirPalace"
)

# Priority overrides per project (default 50 if not listed)
declare -A CI_PRIORITY
CI_PRIORITY["AIRL"]=10
CI_PRIORITY["AIRLOS"]=10
