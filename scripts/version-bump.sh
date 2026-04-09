#!/usr/bin/env bash
# Bump a project's semver version after a successful merge
# Usage: version-bump.sh <project> <bump-type> <approval-spec-id> <issue-ref>
#
# bump-type: patch | minor | major
# Records the bump in project_versions and version_history.
# Writes/updates a VERSION file in the target repo.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DB="$ROOT_DIR/db/workflow.db"
source "$SCRIPT_DIR/lib/user.sh"

if [[ $# -lt 4 ]]; then
    echo "Usage: version-bump.sh <project> <bump-type> <approval-spec-id> <issue-ref>"
    echo "  project:          Project name (AIRL, CairLI, etc.)"
    echo "  bump-type:        patch | minor | major"
    echo "  approval-spec-id: The approval spec triggering this bump"
    echo "  issue-ref:        The issue being resolved"
    exit 1
fi

PROJECT="$1"
BUMP_TYPE="$2"
SPEC_ID="$3"
ISSUE_REF="$4"

# Validate bump type
case "$BUMP_TYPE" in
    patch|minor|major) ;;
    *) echo "Error: Invalid bump-type '$BUMP_TYPE'. Must be: patch, minor, or major"; exit 1 ;;
esac

# Get current version
CURRENT=$(sqlite3 "$DB" "SELECT major || '.' || minor || '.' || patch FROM project_versions WHERE project='$PROJECT';")
if [[ -z "$CURRENT" ]]; then
    echo "Error: Project '$PROJECT' not found in version tracking."; exit 1
fi

MAJOR=$(sqlite3 "$DB" "SELECT major FROM project_versions WHERE project='$PROJECT';")
MINOR=$(sqlite3 "$DB" "SELECT minor FROM project_versions WHERE project='$PROJECT';")
PATCH=$(sqlite3 "$DB" "SELECT patch FROM project_versions WHERE project='$PROJECT';")

# Calculate new version
case "$BUMP_TYPE" in
    patch) NEW_PATCH=$((PATCH + 1)); NEW_MINOR=$MINOR; NEW_MAJOR=$MAJOR ;;
    minor) NEW_PATCH=0; NEW_MINOR=$((MINOR + 1)); NEW_MAJOR=$MAJOR ;;
    major) NEW_PATCH=0; NEW_MINOR=0; NEW_MAJOR=$((MAJOR + 1)) ;;
esac

NEW_VERSION="$NEW_MAJOR.$NEW_MINOR.$NEW_PATCH"

# Update database
sqlite3 "$DB" <<SQL
UPDATE project_versions
SET major=$NEW_MAJOR, minor=$NEW_MINOR, patch=$NEW_PATCH,
    updated_by='$SPEC_ID', updated_at=datetime('now')
WHERE project='$PROJECT';

INSERT INTO version_history (project, from_version, to_version, bump_type, approval_spec, issue_ref)
VALUES ('$PROJECT', '$CURRENT', '$NEW_VERSION', '$BUMP_TYPE', '$SPEC_ID', '$ISSUE_REF');
SQL

# Write VERSION file to the project repo
case "$PROJECT" in
    AIRL)            REPO_PATH="$HOME/repos/AIRL" ;;
    CairLI)          REPO_PATH="$HOME/repos/CairLI" ;;
    airline)         REPO_PATH="$HOME/repos/airline" ;;
    AIRL_castle)     REPO_PATH="$HOME/repos/AIRL_castle" ;;
    airl_kafka_cli)  REPO_PATH="$HOME/repos/airl_kafka_cli" ;;
    AirTraffic)      REPO_PATH="$HOME/repos/AirTraffic" ;;
    airtools)        REPO_PATH="$HOME/repos/airtools" ;;
    AIRLchart)       REPO_PATH="$HOME/repos/AIRLchart" ;;
    AIReqL)          REPO_PATH="$HOME/repos/AIReqL" ;;
    AIRLOS)          REPO_PATH="$HOME/repos/AIRLOS" ;;
    *)               REPO_PATH="$HOME/repos/$PROJECT" ;;
esac

if [[ -d "$REPO_PATH" ]]; then
    echo "$NEW_VERSION" > "$REPO_PATH/VERSION"
    echo "VERSION file updated: $REPO_PATH/VERSION"
fi

bash "$SCRIPT_DIR/audit-log.sh" "merger:workflow:01" "version-bump" "$PROJECT" "$CURRENT → $NEW_VERSION ($BUMP_TYPE) via $SPEC_ID"

echo "=== Version Bump ==="
echo "Project:  $PROJECT"
echo "Previous: $CURRENT"
echo "New:      $NEW_VERSION"
echo "Type:     $BUMP_TYPE"
echo "Spec:     $SPEC_ID"
echo "Issue:    $ISSUE_REF"
