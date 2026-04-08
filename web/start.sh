#!/usr/bin/env bash
# Start the AIRL Workflow Dashboard
# Usage: bash web/start.sh [--port PORT]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
PORT="${2:-7654}"

if [[ ! -f "$DB" ]]; then
  echo "Error: workflow.db not found at $DB"
  echo "Run: bash scripts/init-db.sh"
  exit 1
fi

exec python3 "$SCRIPT_DIR/server.py" --db "$DB" --port "$PORT"
