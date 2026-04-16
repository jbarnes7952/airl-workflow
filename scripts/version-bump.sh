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
FORCE="${5:-}"

# Guard: require merge_status='merged' before allowing version bump
MERGE_STATUS=$(db_exec "$DB" "SELECT merge_status FROM approval_specs WHERE spec_id='$SPEC_ID' AND user_id='$AIRL_USER';" 2>/dev/null || echo "")
if [[ -n "$MERGE_STATUS" && "$MERGE_STATUS" != "merged" ]]; then
    if [[ "$FORCE" == "--force" ]]; then
        echo "WARNING: Forcing version bump — spec '$SPEC_ID' has merge_status='$MERGE_STATUS'"
    else
        echo "Error: Cannot bump version — approval spec '$SPEC_ID' has merge_status='$MERGE_STATUS'. Run merge.sh first."
        echo "Use --force as 5th argument to override."
        exit 1
    fi
fi

# Validate bump type
case "$BUMP_TYPE" in
    patch|minor|major) ;;
    *) echo "Error: Invalid bump-type '$BUMP_TYPE'. Must be: patch, minor, or major"; exit 1 ;;
esac

# Get current version
CURRENT=$(db_exec "$DB" "SELECT major || '.' || minor || '.' || patch FROM project_versions WHERE project='$PROJECT';")
if [[ -z "$CURRENT" ]]; then
    echo "Error: Project '$PROJECT' not found in version tracking."; exit 1
fi

MAJOR=$(db_exec "$DB" "SELECT major FROM project_versions WHERE project='$PROJECT';")
MINOR=$(db_exec "$DB" "SELECT minor FROM project_versions WHERE project='$PROJECT';")
PATCH=$(db_exec "$DB" "SELECT patch FROM project_versions WHERE project='$PROJECT';")

# Calculate new version
case "$BUMP_TYPE" in
    patch) NEW_PATCH=$((PATCH + 1)); NEW_MINOR=$MINOR; NEW_MAJOR=$MAJOR ;;
    minor) NEW_PATCH=0; NEW_MINOR=$((MINOR + 1)); NEW_MAJOR=$MAJOR ;;
    major) NEW_PATCH=0; NEW_MINOR=0; NEW_MAJOR=$((MAJOR + 1)) ;;
esac

NEW_VERSION="$NEW_MAJOR.$NEW_MINOR.$NEW_PATCH"

# Update database
db_exec "$DB" "$(cat <<SQL
UPDATE project_versions
SET major=$NEW_MAJOR, minor=$NEW_MINOR, patch=$NEW_PATCH,
    updated_by='$SPEC_ID', updated_at=datetime('now')
WHERE project='$PROJECT';

INSERT INTO version_history (project, from_version, to_version, bump_type, approval_spec, issue_ref)
VALUES ('$PROJECT', '$CURRENT', '$NEW_VERSION', '$BUMP_TYPE', '$SPEC_ID', '$ISSUE_REF');
SQL
)"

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

# ── AIRL: update ALL version strings ────────────────────────────────────────
# For AIRL, the VERSION file is not enough. Three places must be in sync:
#   1. VERSION (just written above)
#   2. Cargo.toml — version = "x.y.z"
#   3. bootstrap/g3_compiler.airl — hardcoded "g3 x.y.z" strings
# If these diverge, g3 --version lies and the compiler is misidentified.
if [[ "$PROJECT" == "AIRL" && -d "$REPO_PATH" ]]; then
    CARGO_TOML="$REPO_PATH/Cargo.toml"
    G3_COMPILER="$REPO_PATH/bootstrap/g3_compiler.airl"

    # Update Cargo.toml: the first `version = "..."` line in [package]
    if [[ -f "$CARGO_TOML" ]]; then
        # Use sed to replace only the workspace/package version line
        sed -i "s/^version = \"[0-9]*\.[0-9]*\.[0-9]*\"/version = \"$NEW_VERSION\"/" "$CARGO_TOML"
        echo "Cargo.toml updated: version = \"$NEW_VERSION\""
    else
        echo "WARNING: Cargo.toml not found at $CARGO_TOML — manual update required"
    fi

    # Update bootstrap/g3_compiler.airl: all occurrences of "g3 x.y.z"
    if [[ -f "$G3_COMPILER" ]]; then
        sed -i "s/\"g3 [0-9]*\.[0-9]*\.[0-9]*\\\\n\"/\"g3 $NEW_VERSION\\\\n\"/g" "$G3_COMPILER"
        echo "bootstrap/g3_compiler.airl updated: \"g3 $NEW_VERSION\""
    else
        echo "WARNING: bootstrap/g3_compiler.airl not found — manual update required"
    fi

    echo "AIRL version strings synced: $CURRENT → $NEW_VERSION"
    echo "IMPORTANT: Rebuild g3 after this bump:"
    echo "  source ~/.cargo/env && cargo build --release --features aot"
    echo "  bash scripts/build-g3.sh"

    # ── AIRL: push release tag ───────────────────────────────────────────────
    # version-bump.sh IS the release event for AIRL. Push the git tag now so
    # release.yml fires on GitHub. Never rely on a manual follow-up step.
    TAG="v${NEW_VERSION}"
    (
        cd "$REPO_PATH"
        git tag "$TAG" 2>/dev/null && \
        git push origin "$TAG" 2>&1 && \
        echo "Released: $TAG pushed to origin → release.yml triggered"
    ) || echo "WARNING: git tag/push failed for $TAG — push manually: cd $REPO_PATH && git tag $TAG && git push origin $TAG"
    # ── END AIRL RELEASE TAG ────────────────────────────────────────────────
fi
# ── END AIRL VERSION SYNC ────────────────────────────────────────────────────

bash "$SCRIPT_DIR/audit-log.sh" "merger:workflow:01" "version-bump" "$PROJECT" "$CURRENT → $NEW_VERSION ($BUMP_TYPE) via $SPEC_ID"

# Slack notification
if [[ -n "${SLACK_NOTIFY_ENABLED:-}" ]]; then
    source "$SCRIPT_DIR/lib/slack-notify.sh" 2>/dev/null || true
    slack_notify "version_bump" \
        "{\"project\":\"$PROJECT\",\"from_version\":\"$CURRENT\",\"to_version\":\"$NEW_VERSION\",\"bump_type\":\"$BUMP_TYPE\",\"issue_ref\":\"$ISSUE_REF\"}"
fi

# Close any linked GH issue
GH_NUM=$(db_exec "$DB" "SELECT gh_issue_number FROM gh_issues WHERE issue_ref='$ISSUE_REF' LIMIT 1;" 2>/dev/null || true)
GH_REPO=$(db_exec "$DB" "SELECT gh_repo FROM gh_issues WHERE issue_ref='$ISSUE_REF' LIMIT 1;" 2>/dev/null || true)
if [[ -n "$GH_NUM" && -n "$GH_REPO" ]]; then
    MERGE_SHA=$(git -C "$REPO_PATH" rev-parse HEAD 2>/dev/null || echo "unknown")
    bash "$SCRIPT_DIR/gh-close.sh" "$GH_NUM" "$MERGE_SHA" "$NEW_VERSION" "$GH_REPO" || true
fi

echo "=== Version Bump ==="
echo "Project:  $PROJECT"
echo "Previous: $CURRENT"
echo "New:      $NEW_VERSION"
echo "Type:     $BUMP_TYPE"
echo "Spec:     $SPEC_ID"
echo "Issue:    $ISSUE_REF"
