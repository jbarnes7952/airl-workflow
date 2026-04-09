#!/usr/bin/env bash
# Supervisor unblocks Workers when a Requirement Spec is resolved
# Usage: unblock.sh <req-spec-id>
#
# Marks the spec as completed, resolves blocked_workers entries,
# and reactivates any Workers whose dependencies are now all resolved.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

if [[ $# -lt 1 ]]; then
    echo "Usage: unblock.sh <req-spec-id>"
    echo "  req-spec-id: Requirement Spec that has been resolved (e.g., REQ-2026-001)"
    exit 1
fi

SPEC_ID="$1"

# Validate spec exists
SPEC_STATUS=$(sqlite3 "$DB" "SELECT status FROM req_specs WHERE spec_id='$SPEC_ID';")
if [[ -z "$SPEC_STATUS" ]]; then
    echo "Error: Requirement Spec '$SPEC_ID' not found."; exit 1
fi

# Mark spec as completed
sqlite3 "$DB" "UPDATE req_specs SET status='completed', updated_at=datetime('now') WHERE spec_id='$SPEC_ID';"

# Mark blocked_workers entries as resolved
sqlite3 "$DB" "UPDATE blocked_workers SET resolved=1 WHERE req_spec_id='$SPEC_ID';"

# Find Workers who were blocked on this spec and check if all their deps are now resolved
BLOCKED_WORKERS=$(sqlite3 "$DB" "SELECT DISTINCT worker_id FROM blocked_workers WHERE req_spec_id='$SPEC_ID';")

UNBLOCKED=""
for WORKER in $BLOCKED_WORKERS; do
    # Count remaining unresolved dependencies for this Worker
    REMAINING=$(sqlite3 "$DB" "SELECT COUNT(*) FROM blocked_workers WHERE worker_id='$WORKER' AND resolved=0;")
    if [[ "$REMAINING" -eq 0 ]]; then
        sqlite3 "$DB" "UPDATE agents SET status='active', updated_at=datetime('now') WHERE identity='$WORKER';"
        UNBLOCKED="$UNBLOCKED $WORKER"
    fi
done

bash "$SCRIPT_DIR/audit-log.sh" "supervisor:workflow:01" "unblock" "$SPEC_ID" "Resolved; unblocked:${UNBLOCKED:- (none fully unblocked)}"

echo "=== Unblock: $SPEC_ID ==="
echo "Spec:     $SPEC_ID → completed"

if [[ -n "$UNBLOCKED" ]]; then
    echo "Unblocked:$UNBLOCKED"
    echo ""
    echo "These Workers can now resume work."
else
    echo "No Workers fully unblocked (may have other pending dependencies)."
fi
