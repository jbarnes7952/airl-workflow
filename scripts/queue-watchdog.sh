#!/usr/bin/env bash
# queue-watchdog.sh — Inspect the issue queue and emit routing decisions for the Director.
#
# Outputs one line per actionable project group:
#   ROUTE|<issue-ref>|<project>|<supervisor-name>|<title>
#       An active supervisor already exists for this project — forward the issue.
#   SPAWN|<project>|<issue-ref>[,<issue-ref>...]|<title-of-first>
#       No active supervisor for this project — Director should spawn one.
#   FULL|<active>/<max>
#       Supervisor capacity is exhausted — no spawning possible right now.
#   IDLE
#       No actionable work found in the queue.
#
# Read-only: this script never modifies the DB. The Director executes decisions.
# Exit 0 always.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

# ── Capacity ─────────────────────────────────────────────────────────────────
MAX_SUPERVISORS=5
if [[ "$AIRL_USER" == "tbarnes" ]]; then
    MAX_SUPERVISORS=1
fi

ACTIVE_SUPERVISORS=$(db_exec "$DB" \
    "SELECT COUNT(*) FROM agents WHERE role='supervisor' AND status='active';" 2>/dev/null || echo 0)

# ── Query: unblocked queued issues with active-supervisor lookup ──────────────
ISSUES=$(db_exec "$DB" "
    SELECT iq.issue_ref || '|' || iq.project || '|' || iq.title || '|' ||
           COALESCE(
               (SELECT identity FROM agents
                WHERE role='supervisor' AND status='active' AND project=iq.project
                LIMIT 1),
               '')
    FROM issue_queue iq
    WHERE iq.status='queued'
      AND (iq.arch_constraint IS NULL OR iq.arch_constraint='$AIRL_ARCH')
      AND (iq.blocked_by IS NULL OR EXISTS (
          SELECT 1 FROM issue_queue dep
          WHERE dep.issue_ref=iq.blocked_by AND dep.status='completed'
      ))
    ORDER BY iq.priority ASC, iq.id ASC;
" 2>/dev/null || true)

if [[ -z "$ISSUES" ]]; then
    echo "IDLE"
    exit 0
fi

# ── Group by project ──────────────────────────────────────────────────────────
# Track projects already handled this run to avoid duplicate lines.
declare -A SEEN_PROJECTS
# Track how many new supervisors we'd spawn (to respect capacity within one run).
PENDING_SPAWNS=0
OUTPUT_LINES=()

while IFS='|' read -r ISSUE_REF PROJECT TITLE ACTIVE_SUP; do
    [[ -z "$ISSUE_REF" ]] && continue

    # Already emitted a decision for this project this run
    if [[ -n "${SEEN_PROJECTS[$PROJECT]:-}" ]]; then
        # For SPAWN projects: append the additional issue ref to the last SPAWN line
        if [[ "${SEEN_PROJECTS[$PROJECT]}" == "SPAWN" ]]; then
            # Find the matching SPAWN line and append the issue ref
            for i in "${!OUTPUT_LINES[@]}"; do
                if [[ "${OUTPUT_LINES[$i]}" == SPAWN\|${PROJECT}\|* ]]; then
                    OUTPUT_LINES[$i]="${OUTPUT_LINES[$i]},${ISSUE_REF}"
                    break
                fi
            done
        fi
        # ROUTE: only route the first issue — supervisor handles rest naturally
        continue
    fi

    if [[ -n "$ACTIVE_SUP" ]]; then
        # Active supervisor exists — route to them
        OUTPUT_LINES+=("ROUTE|${ISSUE_REF}|${PROJECT}|${ACTIVE_SUP}|${TITLE}")
        SEEN_PROJECTS[$PROJECT]="ROUTE"
    else
        # Need a new supervisor — check capacity
        TOTAL_WOULD_BE=$(( ACTIVE_SUPERVISORS + PENDING_SPAWNS ))
        if [[ "$TOTAL_WOULD_BE" -ge "$MAX_SUPERVISORS" ]]; then
            OUTPUT_LINES+=("FULL|${ACTIVE_SUPERVISORS}/${MAX_SUPERVISORS} (need supervisor for ${PROJECT})")
            SEEN_PROJECTS[$PROJECT]="FULL"
        else
            OUTPUT_LINES+=("SPAWN|${PROJECT}|${ISSUE_REF}|${TITLE}")
            SEEN_PROJECTS[$PROJECT]="SPAWN"
            PENDING_SPAWNS=$(( PENDING_SPAWNS + 1 ))
        fi
    fi
done <<< "$ISSUES"

if [[ ${#OUTPUT_LINES[@]} -eq 0 ]]; then
    echo "IDLE"
    exit 0
fi

for line in "${OUTPUT_LINES[@]}"; do
    echo "$line"
done

exit 0
