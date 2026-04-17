#!/usr/bin/env python3
"""
AIRL Workflow Dashboard — HTTP server
Serves /api/data (JSON) and static files from web/
Usage: python3 web/server.py [--db PATH] [--port PORT]
Run from the project root directory.
"""

import argparse
import json
import os
import sqlite3
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor, as_completed
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

DEFAULT_DB = os.path.join(os.path.dirname(__file__), '..', 'db', 'workflow.db')
DEFAULT_PORT = 7654
WEB_DIR = os.path.dirname(os.path.abspath(__file__))

REPOS_HOME = os.path.expanduser('~/repos')
GH_OWNER   = 'minimumbuilds'

# All ecosystem repos in display order
ECOSYSTEM_REPOS = [
    'AIRL', 'CairLI', 'airline', 'AIRL_castle', 'airl_kafka_cli',
    'AirTraffic', 'AirLog', 'AIReqL', 'airtools', 'AIRLchart',
    'AIRL_bench', 'kafka_sdk_bench', 'AIRLOS', 'canopy', 'AirMux',
    'AirPalace', 'AirVault', 'AirSQL',
]


def _git_last_commit(repo_path: str) -> dict:
    """Return {hash, subject, iso} for the most recent commit, or empty dict."""
    try:
        out = subprocess.check_output(
            ['git', '-C', repo_path, 'log', '-1', '--format=%h\x1f%s\x1f%cI'],
            stderr=subprocess.DEVNULL, timeout=5,
        ).decode().strip()
        if not out:
            return {}
        parts = out.split('\x1f', 2)
        return {'hash': parts[0], 'subject': parts[1], 'iso': parts[2]} if len(parts) == 3 else {}
    except Exception:
        return {}


def _read_version(repo_path: str) -> str:
    """Read VERSION file; fall back to Cargo.toml version field."""
    vf = os.path.join(repo_path, 'VERSION')
    if os.path.exists(vf):
        return open(vf).read().strip()
    cargo = os.path.join(repo_path, 'Cargo.toml')
    if os.path.exists(cargo):
        for line in open(cargo):
            if line.startswith('version'):
                return line.split('"')[1] if '"' in line else ''
    return ''


def _gh_ci_status(repo_name: str) -> dict:
    """Return {status, conclusion, event} for the latest GH Actions run."""
    try:
        out = subprocess.check_output(
            ['gh', 'run', 'list', '-R', f'{GH_OWNER}/{repo_name}',
             '--limit', '1', '--json', 'status,conclusion,event,displayTitle,updatedAt'],
            stderr=subprocess.DEVNULL, timeout=15,
        ).decode().strip()
        runs = json.loads(out) if out else []
        return runs[0] if runs else {}
    except Exception:
        return {}


def query_repos() -> list:
    """Collect stats for all ecosystem repos in parallel."""
    def collect(name):
        path = os.path.join(REPOS_HOME, name)
        exists = os.path.isdir(os.path.join(path, '.git'))
        if not exists:
            return {'name': name, 'exists': False}
        commit  = _git_last_commit(path)
        version = _read_version(path)
        ci      = _gh_ci_status(name)
        return {
            'name':    name,
            'exists':  True,
            'commit':  commit,
            'version': version,
            'ci':      ci,
        }

    results = {}
    with ThreadPoolExecutor(max_workers=8) as ex:
        futs = {ex.submit(collect, r): r for r in ECOSYSTEM_REPOS}
        for f in as_completed(futs):
            r = futs[f]
            try:
                results[r] = f.result()
            except Exception as e:
                results[r] = {'name': r, 'exists': False, 'error': str(e)}

    return [results[r] for r in ECOSYSTEM_REPOS]

MIME = {
    '.html': 'text/html; charset=utf-8',
    '.css':  'text/css',
    '.js':   'application/javascript',
    '.json': 'application/json',
    '.ico':  'image/x-icon',
}


def _table_exists(cursor, name: str) -> bool:
    cursor.execute("SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name=?", (name,))
    return cursor.fetchone()[0] > 0


def query_all(db_path: str, user_filter: str = '') -> dict:
    con = sqlite3.connect(f'file:{db_path}?mode=ro', uri=True)
    con.execute('PRAGMA busy_timeout=5000')
    con.row_factory = sqlite3.Row
    c = con.cursor()

    def rows(sql, params=()):
        c.execute(sql, params)
        return [dict(r) for r in c.fetchall()]

    def scalar(sql, params=()):
        c.execute(sql, params)
        row = c.fetchone()
        return row[0] if row else 0

    # Stats are always global (not filtered by user)
    stats = {
        'issues_queued':      scalar("SELECT COUNT(*) FROM issue_queue WHERE status='queued'"),
        'issues_assigned':    scalar("SELECT COUNT(*) FROM issue_queue WHERE status='assigned'"),
        'issues_completed':   scalar("SELECT COUNT(*) FROM issue_queue WHERE status='completed'"),
        'issues_cancelled':   scalar("SELECT COUNT(*) FROM issue_queue WHERE status='cancelled'"),
        'active_workers':     scalar("SELECT COUNT(*) FROM agents WHERE status='active' AND role NOT IN ('director')"),
        'blocked_workers':    scalar("SELECT COUNT(*) FROM agents WHERE status='blocked' AND role NOT IN ('director')"),
        'pending_merges':     scalar("SELECT COUNT(*) FROM approval_specs WHERE merge_status='pending'"),
        'open_escalations':   scalar("SELECT COUNT(*) FROM escalations WHERE resolution_status='open'"),
        'total_issues':       scalar("SELECT COUNT(*) FROM issue_queue"),
        'total_worktrees':    scalar("SELECT COUNT(*) FROM worktrees"),
        'gh_pending_triage':  scalar("SELECT COUNT(*) FROM gh_issues WHERE workflow_stage='pending_triage'") if _table_exists(c, 'gh_issues') else 0,
        'gh_awaiting_review': scalar("SELECT COUNT(*) FROM gh_issues WHERE workflow_stage IN ('plan_review','spec_review')") if _table_exists(c, 'gh_issues') else 0,
    }

    uf_clause = 'AND user_id = ?' if user_filter else ''
    uf_params = (user_filter,) if user_filter else ()
    # issue_queue uses creator_id (renamed from user_id)
    iq_uf_clause = 'AND creator_id = ?' if user_filter else ''

    issues = rows(f"""
        SELECT id, project, issue_ref, creator_id AS user_id, title, priority, status,
               assigned_to, worker_user_id, created_at, updated_at
        FROM issue_queue
        WHERE 1=1 {iq_uf_clause}
        ORDER BY
            CASE status WHEN 'assigned' THEN 0 WHEN 'queued' THEN 1 ELSE 2 END,
            priority ASC,
            updated_at DESC
    """, uf_params)

    worktrees = rows(f"""
        SELECT name, user_id, repo, issue_ref, worker_id, status, created_at, updated_at
        FROM worktrees
        WHERE 1=1 {uf_clause}
        ORDER BY
            CASE status WHEN 'active' THEN 0 WHEN 'submitted' THEN 1
                        WHEN 'merged' THEN 2 ELSE 3 END,
            updated_at DESC
    """, uf_params)

    approvals = rows(f"""
        SELECT spec_id, project, user_id, worker_id, issue_ref, summary, test_results,
               g3_verified, critic_status, merge_status, artifact_path, created_at
        FROM approval_specs
        WHERE 1=1 {uf_clause}
        ORDER BY created_at DESC
    """, uf_params)

    escalations = rows("""
        SELECT report_id, submission_type, worker_id, issue_ref, reason,
               critic_category, recommended_action, resolution_status,
               artifact_path, created_at, resolved_at
        FROM escalations
        ORDER BY
            CASE resolution_status WHEN 'open' THEN 0 ELSE 1 END,
            created_at DESC
    """)

    versions = rows("""
        SELECT project, major, minor, patch, updated_by, updated_at
        FROM project_versions
        ORDER BY project ASC
    """)

    version_history = rows("""
        SELECT project, from_version, to_version, bump_type,
               approval_spec, issue_ref, bumped_at
        FROM version_history
        ORDER BY bumped_at DESC
        LIMIT 50
    """)

    agents = rows(f"""
        SELECT identity, user_id, role, project, status, parent_identity, created_at, updated_at
        FROM agents
        WHERE 1=1 {uf_clause}
        ORDER BY
            CASE status WHEN 'active' THEN 0 WHEN 'blocked' THEN 1 ELSE 2 END,
            CASE role WHEN 'director' THEN 0 WHEN 'supervisor' THEN 1 ELSE 2 END,
            identity
    """, uf_params)

    audit = rows("""
        SELECT id, actor, action, target, detail, logged_at
        FROM audit_log
        ORDER BY logged_at DESC
        LIMIT 100
    """)

    req_specs = rows("""
        SELECT spec_id, requesting_agent, source_repo, target_repo,
               reason, proposed_change, priority, status,
               artifact_path, created_at, updated_at
        FROM req_specs
        ORDER BY
            CASE status WHEN 'pending_review' THEN 0 WHEN 'approved' THEN 1
                        WHEN 'dispatched' THEN 2 ELSE 3 END,
            created_at DESC
    """)

    gh_issues = []
    if _table_exists(c, 'gh_issues'):
        gh_issues = rows("""
            SELECT id, gh_issue_number, gh_repo, gh_url, title, workflow_stage,
                   project, priority, issue_ref, created_at, updated_at
            FROM gh_issues
            ORDER BY
                CASE workflow_stage
                    WHEN 'pending_triage' THEN 0 WHEN 'plan_review'  THEN 1
                    WHEN 'spec_review'    THEN 2 WHEN 'plan_pending' THEN 3
                    WHEN 'spec_pending'   THEN 4 WHEN 'dispatched'   THEN 5
                    WHEN 'in_progress'    THEN 6 ELSE 7
                END,
                created_at DESC
        """)

    # Collect distinct user_ids across all user-namespaced tables (always unfiltered, for dropdown)
    all_user_rows = rows("""
        SELECT DISTINCT user_id FROM (
            SELECT creator_id AS user_id FROM issue_queue WHERE creator_id IS NOT NULL
            UNION SELECT user_id FROM worktrees WHERE user_id IS NOT NULL
            UNION SELECT user_id FROM agents WHERE user_id IS NOT NULL
        ) ORDER BY user_id
    """)
    user_ids = [r['user_id'] for r in all_user_rows]

    con.close()

    return {
        'stats': stats,
        'users': user_ids,
        'issues': issues,
        'worktrees': worktrees,
        'approvals': approvals,
        'escalations': escalations,
        'versions': versions,
        'version_history': version_history,
        'agents': agents,
        'audit': audit,
        'req_specs': req_specs,
        'gh_issues': gh_issues,
        'current_user': None,  # filled in by Handler with env-derived value
    }


class Handler(BaseHTTPRequestHandler):
    db_path = DEFAULT_DB

    def log_message(self, fmt, *args):
        # Suppress per-request noise; only log errors
        if args and str(args[1]) not in ('200', '304'):
            super().log_message(fmt, *args)

    def send_json(self, data, status=200):
        body = json.dumps(data, default=str).encode('utf-8')
        self.send_response(status)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Access-Control-Allow-Origin', '*')
        self.end_headers()
        self.wfile.write(body)

    def send_file(self, path: str):
        try:
            with open(path, 'rb') as f:
                body = f.read()
            ext = Path(path).suffix.lower()
            mime = MIME.get(ext, 'application/octet-stream')
            self.send_response(200)
            self.send_header('Content-Type', mime)
            self.send_header('Content-Length', str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        except FileNotFoundError:
            self.send_response(404)
            self.end_headers()
            self.wfile.write(b'Not found')

    @staticmethod
    def _current_user():
        try:
            return os.environ.get('AIRL_USER') or os.getlogin()
        except Exception:
            return ''

    def do_GET(self):
        from urllib.parse import urlparse, parse_qs
        parsed = urlparse(self.path)
        path = parsed.path
        params = parse_qs(parsed.query)

        if path == '/api/data':
            try:
                user_filter = params.get('user', [''])[0]
                data = query_all(self.db_path, user_filter=user_filter)
                data['current_user'] = self._current_user()
                self.send_json(data)
            except Exception as e:
                self.send_json({'error': str(e)}, status=500)
            return

        if path == '/api/repos':
            try:
                self.send_json(query_repos())
            except Exception as e:
                self.send_json({'error': str(e)}, status=500)
            return

        # Static files
        if path == '/' or path == '':
            path = '/index.html'

        file_path = os.path.join(WEB_DIR, path.lstrip('/'))
        # Security: prevent path traversal
        if not os.path.abspath(file_path).startswith(os.path.abspath(WEB_DIR)):
            self.send_response(403)
            self.end_headers()
            return

        self.send_file(file_path)

    def do_POST(self):
        from urllib.parse import urlparse
        path = urlparse(self.path).path
        length = int(self.headers.get('Content-Length', 0))
        body = json.loads(self.rfile.read(length)) if length else {}

        if path == '/api/triage':
            number = str(int(body.get('number', 0)))
            decision = body.get('decision', '')
            project  = body.get('project', '')
            if not number or decision not in ('accept', 'reject'):
                self.send_json({'error': 'number and decision (accept|reject) required'}, status=400)
                return
            script = os.path.join(os.path.dirname(self.db_path), '..', 'scripts', 'gh-triage.sh')
            cmd = ['bash', os.path.abspath(script), number, decision]
            if project:
                cmd.append(project)
            try:
                result = subprocess.run(cmd, capture_output=True, text=True, timeout=30)
                if result.returncode == 0:
                    self.send_json({'ok': True, 'output': result.stdout.strip()})
                else:
                    self.send_json({'error': result.stderr.strip() or result.stdout.strip()}, status=500)
            except Exception as e:
                self.send_json({'error': str(e)}, status=500)
            return

        if path == '/api/gh-approve':
            number   = str(int(body.get('number', 0)))
            stage    = body.get('stage', '')
            decision = body.get('decision', '')
            if not number or stage not in ('plan', 'spec') or decision not in ('approve', 'reject'):
                self.send_json({'error': 'number, stage (plan|spec), and decision (approve|reject) required'}, status=400)
                return
            script = os.path.join(os.path.dirname(self.db_path), '..', 'scripts', 'gh-approve.sh')
            cmd = ['bash', os.path.abspath(script), stage, number, '', decision]
            try:
                result = subprocess.run(cmd, capture_output=True, text=True, timeout=30)
                if result.returncode == 0:
                    self.send_json({'ok': True, 'output': result.stdout.strip()})
                else:
                    self.send_json({'error': result.stderr.strip() or result.stdout.strip()}, status=500)
            except Exception as e:
                self.send_json({'error': str(e)}, status=500)
            return

        self.send_response(404)
        self.end_headers()
        self.wfile.write(b'Not found')


def main():
    parser = argparse.ArgumentParser(description='AIRL Workflow Dashboard')
    parser.add_argument('--db', default=DEFAULT_DB, help='Path to workflow.db')
    parser.add_argument('--port', type=int, default=DEFAULT_PORT, help='Port to listen on')
    args = parser.parse_args()

    db_path = os.path.abspath(args.db)
    if not os.path.exists(db_path):
        print(f'Error: database not found: {db_path}', file=sys.stderr)
        sys.exit(1)

    Handler.db_path = db_path

    server = HTTPServer(('0.0.0.0', args.port), Handler)
    print(f'AIRL Workflow Dashboard')
    print(f'  DB:   {db_path}')
    print(f'  URL:  http://0.0.0.0:{args.port}')
    print(f'  Stop: Ctrl-C')
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print('\nStopped.')


if __name__ == '__main__':
    main()
