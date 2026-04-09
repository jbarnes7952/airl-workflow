#!/usr/bin/env bash
# Resolve AIRL_USER — defaults to Unix username. Sourced by all scripts.
AIRL_USER="${AIRL_USER:-$(whoami)}"
export AIRL_USER
