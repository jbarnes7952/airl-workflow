#!/usr/bin/env bash
# reconcile-orphans.sh — detect assigned queue rows whose supervisor has gone
# idle/silent, check Gitea for an open PR, merge it, and close the queue row.
#
# Run by the Director periodically (every N turns) or by the operator directly.
# Requires: psql (libpq client), python3 (stdlib only), ~/.atc-client.env or
# PGPASSWORD env var.
#
# Connection config: loaded from config/config.yaml via scripts/lib/load-config.sh,
# then layered with ~/.atc-client.env, then standard libpq env vars
# (PGHOST/PGPORT/PGUSER/PGPASSWORD/PGDATABASE). Hardcoded defaults are last resort.
#
# Gitea config: GITEA_URL (from config/config.yaml or env) and GITEA_TOKEN
# read from ~/.netrc machine entry for the host, or GITEA_TOKEN env var.
set -euo pipefail

# Load central config, then layer in the local ~/.atc-client.env if present.
_script_dir="$(cd "$(dirname "$0")" && pwd)"
# shellcheck disable=SC1091
source "$_script_dir/lib/load-config.sh"
if [[ -f "${ATC_CLIENT_ENV:-$HOME/.atc-client.env}" ]]; then
    set -a; source "${ATC_CLIENT_ENV:-$HOME/.atc-client.env}"; set +a
fi

: "${GITEA_URL:=http://192.168.0.135:8418}"
: "${PGHOST:=192.168.0.135}"
: "${PGPORT:=5433}"
: "${PGUSER:=atc}"
: "${PGDATABASE:=atc}"
export PGHOST PGPORT PGUSER PGDATABASE PGCONNECT_TIMEOUT="${PGCONNECT_TIMEOUT:-5}"
[[ -n "${PGPASSWORD:-}" ]] && export PGPASSWORD

if ! command -v psql >/dev/null 2>&1; then
    echo "[reconcile-orphans] psql not found — install postgresql-client" >&2
    exit 1
fi

# Quick connectivity check — fail loudly (this is operator-invoked, not a
# silent hook, so a clear error is better than failing open).
if ! psql -tAq -c "SELECT 1" >/dev/null 2>&1; then
    echo "[reconcile-orphans] cannot reach ATC Postgres at ${PGHOST}:${PGPORT}" >&2
    exit 1
fi

# --- Resolve Gitea token ---
if [[ -z "${GITEA_TOKEN:-}" ]]; then
    GITEA_HOST="${GITEA_URL#http://}"
    GITEA_HOST="${GITEA_HOST#https://}"
    GITEA_HOST="${GITEA_HOST%%/*}"
    GITEA_TOKEN="$(awk -v host="$GITEA_HOST" '
        /machine/ { cur=$2; next }
        /password/ && cur==host { print $2; exit }
    ' "$HOME/.netrc" 2>/dev/null || true)"
fi

if [[ -z "${GITEA_TOKEN:-}" ]]; then
    echo "[reconcile-orphans] GITEA_TOKEN not set and no ~/.netrc entry" >&2
    echo "  Set GITEA_TOKEN or add 'machine <host> login ... password ...' to ~/.netrc" >&2
    exit 1
fi

# --- Fetch orphaned rows: assigned rows with idle/silent supervisors ---
ORPHAN_JSON="$(psql -tAq -c "
SELECT COALESCE(json_agg(r), '[]'::json) FROM (
    SELECT
        q.issue_ref,
        q.project,
        q.assigned_to,
        a.status AS sup_status,
        EXTRACT(EPOCH FROM (now() - a.last_heartbeat))::int AS heartbeat_age_s
    FROM issue_queue q
    JOIN agents a ON a.identity = q.assigned_to
    WHERE q.status = 'assigned'
      AND (
          a.status IN ('idle', 'silent')
          OR (a.last_heartbeat IS NOT NULL
              AND now() - a.last_heartbeat > INTERVAL '30 minutes')
      )
    ORDER BY q.updated_at
) r;
" 2>/dev/null || echo "[]")"

if [[ "$ORPHAN_JSON" == "[]" ]]; then
    echo "[reconcile-orphans] no orphaned rows found"
    exit 0
fi

# --- Process each orphan: check Gitea, merge PR, close queue row ---
# issue_ref values come from our own DB and must be safe identifiers;
# validate before use to prevent injection in psql -v variable substitution.
python3 - "$ORPHAN_JSON" "$GITEA_URL" "$GITEA_TOKEN" \
    "$PGHOST" "$PGPORT" "$PGUSER" "$PGDATABASE" "${PGPASSWORD:-}" <<'PYEOF'
import json, os, re, subprocess, sys, urllib.request, urllib.error

rows_json, gitea_url, gitea_token, \
    pg_host, pg_port, pg_user, pg_db, pg_pass = sys.argv[1:]

SAFE_REF = re.compile(r'^[a-zA-Z0-9][a-zA-Z0-9_-]*$')

REPO_MAP = {
    # airl-workflow and AIRL are excluded from workflow dispatch
    "AirVault":       "MinimumBuilds/AirVault",
    "airl_kafka_cli": "MinimumBuilds/airl_kafka_cli",
    "AirGate":        "MinimumBuilds/AirGate",
    "AirMux":         "MinimumBuilds/AirMux",
    "AIRLOS":         "MinimumBuilds/AIRLOS",
    "CairLI":         "MinimumBuilds/CairLI",
}

def gitea_get(path):
    req = urllib.request.Request(
        f"{gitea_url.rstrip('/')}{path}",
        headers={"Authorization": f"token {gitea_token}"})
    with urllib.request.urlopen(req, timeout=10) as r:
        return json.loads(r.read())

def gitea_post(path, data):
    req = urllib.request.Request(
        f"{gitea_url.rstrip('/')}{path}",
        data=json.dumps(data).encode(),
        headers={"Authorization": f"token {gitea_token}",
                 "Content-Type": "application/json"},
        method="POST")
    with urllib.request.urlopen(req, timeout=15) as r:
        return r.status

def psql_close_row(issue_ref, pr_num, gitea_repo):
    """Close the queue row and write audit log using psql -v for safe quoting."""
    env = {
        **os.environ,
        "PGHOST": pg_host, "PGPORT": pg_port,
        "PGUSER": pg_user, "PGDATABASE": pg_db,
    }
    if pg_pass:
        env["PGPASSWORD"] = pg_pass

    # Use psql variable substitution — values are shell-quoted by psql itself,
    # preventing injection even for unusual issue_ref characters.
    sql = """
UPDATE issue_queue
   SET status = 'completed', updated_at = now()
 WHERE issue_ref = :'v_ref' AND status = 'assigned';
INSERT INTO audit_log (actor, action, target, detail, logged_at)
VALUES ('reconcile-orphans', 'close_queue_row', :'v_ref',
        jsonb_build_object('pr', :v_pr::int,
                           'repo', :'v_repo',
                           'reason', 'supervisor_orphan'),
        now());
"""
    result = subprocess.run(
        ["psql", "-tAq",
         "-v", f"v_ref={issue_ref}",
         "-v", f"v_pr={pr_num}",
         "-v", f"v_repo={gitea_repo}",
         "-c", sql],
        capture_output=True, text=True, env=env)
    return result.returncode, result.stderr.strip()

rows = json.loads(rows_json)
if not rows:
    print("[reconcile-orphans] no orphaned rows found")
    sys.exit(0)

merged, skipped = [], []

for row in rows:
    issue_ref  = row["issue_ref"]
    project    = row["project"]
    sup_status = row["sup_status"]
    age_s      = row.get("heartbeat_age_s") or 0
    age_desc   = f"{age_s // 60}m ago" if age_s else "unknown"

    # Validate issue_ref before use — defensive against unexpected DB content.
    if not SAFE_REF.match(issue_ref):
        print(f"[reconcile-orphans] skipping {issue_ref!r}: unsafe characters",
              file=sys.stderr)
        skipped.append({"issue_ref": issue_ref, "reason": "unsafe_ref"})
        continue

    print(f"[reconcile-orphans] orphan: {issue_ref}  project={project}"
          f"  supervisor={row['assigned_to']}  sup_status={sup_status}"
          f"  heartbeat={age_desc}")

    gitea_repo = REPO_MAP.get(project, f"MinimumBuilds/{project}")

    try:
        prs = gitea_get(f"/api/v1/repos/{gitea_repo}/pulls?state=open&limit=50")
    except urllib.error.HTTPError as e:
        print(f"  Gitea error fetching PRs: {e.code} — skipping", file=sys.stderr)
        skipped.append({"issue_ref": issue_ref, "reason": f"gitea_error:{e.code}"})
        continue
    except Exception as e:
        print(f"  Gitea error: {e} — skipping", file=sys.stderr)
        skipped.append({"issue_ref": issue_ref, "reason": f"gitea_error:{e}"})
        continue

    # Match PR whose head branch or title contains the issue_ref.
    issue_slug = issue_ref.replace("_", "-").lower()
    matching_pr = None
    for pr in prs:
        head_ref = ((pr.get("head") or {}).get("ref") or "").lower()
        pr_title = pr.get("title", "").lower().replace(" ", "-")
        if issue_slug in head_ref or issue_slug in pr_title:
            matching_pr = pr
            break

    if not matching_pr:
        print(f"  no open PR found in {gitea_repo} — skipping "
              f"(Director will cancel+re-dispatch if needed)")
        skipped.append({"issue_ref": issue_ref, "reason": "no_open_pr"})
        continue

    pr_num   = matching_pr["number"]
    pr_title = matching_pr["title"]
    print(f"  found PR #{pr_num}: {pr_title}")
    print(f"  merging (squash)...")

    try:
        status = gitea_post(
            f"/api/v1/repos/{gitea_repo}/pulls/{pr_num}/merge",
            {"Do": "squash",
             "merge_message_field": "auto-merge: supervisor orphan reconciliation",
             "delete_branch_after_merge": True})
        print(f"  merged (HTTP {status})")
    except urllib.error.HTTPError as e:
        body = "(no body)"
        try: body = e.read().decode()
        except Exception: pass
        print(f"  merge failed: {e.code} {body}", file=sys.stderr)
        skipped.append({"issue_ref": issue_ref, "reason": f"merge_failed:{e.code}"})
        continue
    except Exception as e:
        print(f"  merge error: {e}", file=sys.stderr)
        skipped.append({"issue_ref": issue_ref, "reason": f"merge_error:{e}"})
        continue

    rc, err = psql_close_row(issue_ref, pr_num, gitea_repo)
    if rc == 0:
        print(f"  closed queue row for {issue_ref}")
        merged.append({"issue_ref": issue_ref, "pr": pr_num, "repo": gitea_repo})
    else:
        print(f"  failed to close queue row: {err}", file=sys.stderr)
        skipped.append({"issue_ref": issue_ref,
                        "reason": f"queue_close_failed:{err[:80]}"})

print()
print(f"[reconcile-orphans] done — merged={len(merged)} skipped={len(skipped)}")
for m in merged:
    print(f"  merged:  {m['issue_ref']}  PR #{m['pr']}  repo={m['repo']}")
for s in skipped:
    print(f"  skipped: {s['issue_ref']}  reason={s['reason']}")
PYEOF
