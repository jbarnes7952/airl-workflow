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
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

DEFAULT_DB = os.path.join(os.path.dirname(__file__), '..', 'db', 'workflow.db')
DEFAULT_PORT = 7654
WEB_DIR = os.path.dirname(os.path.abspath(__file__))

MIME = {
    '.html': 'text/html; charset=utf-8',
    '.css':  'text/css',
    '.js':   'application/javascript',
    '.json': 'application/json',
    '.ico':  'image/x-icon',
}


def query_all(db_path: str, user_filter: str = '') -> dict:
    con = sqlite3.connect(f'file:{db_path}?mode=ro', uri=True)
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
        'issues_queued':    scalar("SELECT COUNT(*) FROM issue_queue WHERE status='queued'"),
        'issues_assigned':  scalar("SELECT COUNT(*) FROM issue_queue WHERE status='assigned'"),
        'issues_completed': scalar("SELECT COUNT(*) FROM issue_queue WHERE status='completed'"),
        'issues_cancelled': scalar("SELECT COUNT(*) FROM issue_queue WHERE status='cancelled'"),
        'active_workers':   scalar("SELECT COUNT(*) FROM agents WHERE status='active' AND role='worker'"),
        'blocked_workers':  scalar("SELECT COUNT(*) FROM agents WHERE status='blocked' AND role='worker'"),
        'pending_merges':   scalar("SELECT COUNT(*) FROM approval_specs WHERE merge_status='pending'"),
        'open_escalations': scalar("SELECT COUNT(*) FROM escalations WHERE resolution_status='open'"),
        'total_issues':     scalar("SELECT COUNT(*) FROM issue_queue"),
        'total_worktrees':  scalar("SELECT COUNT(*) FROM worktrees"),
    }

    uf_clause = 'AND user_id = ?' if user_filter else ''
    uf_params = (user_filter,) if user_filter else ()

    issues = rows(f"""
        SELECT id, project, issue_ref, user_id, title, priority, status, assigned_to,
               created_at, updated_at
        FROM issue_queue
        WHERE 1=1 {uf_clause}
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
        SELECT identity, user_id, role, project, status, created_at, updated_at
        FROM agents
        WHERE 1=1 {uf_clause}
        ORDER BY
            CASE status WHEN 'active' THEN 0 WHEN 'blocked' THEN 1 ELSE 2 END,
            role, identity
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

    # Collect distinct user_ids across all user-namespaced tables (always unfiltered, for dropdown)
    all_user_rows = rows("""
        SELECT DISTINCT user_id FROM (
            SELECT user_id FROM issue_queue WHERE user_id IS NOT NULL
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

    server = HTTPServer(('localhost', args.port), Handler)
    print(f'AIRL Workflow Dashboard')
    print(f'  DB:   {db_path}')
    print(f'  URL:  http://localhost:{args.port}')
    print(f'  Stop: Ctrl-C')
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print('\nStopped.')


if __name__ == '__main__':
    main()
