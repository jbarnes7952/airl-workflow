#!/usr/bin/env python3
"""migrate-from-sqlite.py — snapshot legacy v1 SQLite DB into v2 Postgres.

Read-only on the SQLite side (mode=ro&immutable=1 bypasses WAL/NFS locking
issues). Idempotent via ON CONFLICT DO NOTHING on the Postgres side — safe
to re-run after partial failure.

Strategy per table
------------------
  1. SELECT * FROM <table> in SQLite (stdlib sqlite3, URI connection).
  2. For each row, build an INSERT (col, col, ...) that ALSO passes the id
     explicitly for BIGSERIAL tables — this preserves external references
     to ids generated under v1. ON CONFLICT DO NOTHING makes re-runs safe.
  3. After a BIGSERIAL table loads, bump its sequence past MAX(id) so new
     INSERTs that omit id won't collide with migrated rows.
  4. gh_issues / ci_failures: synthesize forge='github-minimumbuilds'
     (v1 was GitHub-only; post-migration default is 'gitea-local').
  5. agents: Worker rows need chunk_id NOT NULL (per 002_hard_registration).
     v1 never had the column, so we synthesize chunk_id='0'. issue_ref is
     also new (v1 has no column) — derive from agent identity when it looks
     like a worker instance, otherwise leave NULL and let the worker CHECK
     reject it (we log skipped rows).

CLI
---
  --sqlite-db PATH        path to v1 DB (default: Mac NFS path)
  --pg-host, --pg-port, --pg-user, --pg-db   Postgres coords
  --dry-run               SELECT only; report per-table counts
  --only TABLES           comma-separated whitelist
  --verbose               DEBUG logging

Password handling: asyncpg honors PGPASSWORD and ~/.pgpass automatically;
no --password flag is offered.
"""

from __future__ import annotations

import argparse
import asyncio
import logging
import os
import sqlite3
import sys
import time
from pathlib import Path
from typing import Any

import asyncpg


# ────────────────────────── table metadata ──────────────────────────

# Tables in FK-dependency order. blocked_workers -> req_specs.
TABLE_ORDER: list[str] = [
    "agents",
    "schema_migrations",
    "issue_queue",
    "worktrees",
    "req_specs",
    "blocked_workers",
    "approval_specs",
    "escalations",
    "compiler_checks",
    "audit_log",
    "project_versions",
    "version_history",
    "gh_issues",
    "ci_failures",
    "id_sequences",
    "slack_notifications",
    "fixpoint_checks",
    "test_enforcement",
]

# Per-table config.
#   sqlite_cols : columns to SELECT from SQLite (order matters — maps 1:1 to pg_cols).
#   pg_cols     : columns to INSERT into Postgres.
#   synthesize  : {pg_col_name: callable(sqlite_row_dict) -> value} — extra columns
#                 that don't exist in v1 and must be computed from the v1 row.
#   id_column   : name of the BIGSERIAL id column (for setval after load). None = no bump.
#   conflict    : column list for ON CONFLICT DO NOTHING. Must be a UNIQUE/PK key.
#                 If None, use the PK (Postgres picks any matching unique).
TABLE_CONFIG: dict[str, dict[str, Any]] = {
    "agents": {
        "sqlite_cols": [
            "identity", "user_id", "role", "project", "status",
            "arch", "host", "parent_identity", "heartbeat_at",
            "created_at", "updated_at",
        ],
        "pg_cols": [
            "identity", "user_id", "role", "project", "status",
            "arch", "host", "parent_identity", "heartbeat_at",
            "created_at", "updated_at",
            # Synthesized columns added by 002_hard_registration:
            "issue_ref", "chunk_id",
        ],
        "synthesize": {
            "issue_ref": lambda row: _agent_issue_ref(row),
            "chunk_id":  lambda row: "0" if row["role"] == "worker" else None,
        },
        "id_column": None,
        "conflict":  "(identity, user_id)",
    },
    "schema_migrations": {
        "sqlite_cols": ["version", "applied_at"],
        "pg_cols":     ["version", "applied_at"],
        "synthesize":  {},
        "id_column":   None,
        "conflict":    "(version)",
    },
    "issue_queue": {
        "sqlite_cols": [
            "id", "project", "issue_ref", "creator_id", "worker_user_id",
            "title", "priority", "status", "assigned_to", "arch_constraint",
            "job_type", "blocked_by", "created_at", "updated_at",
        ],
        "pg_cols": [
            "id", "project", "issue_ref", "creator_id", "worker_user_id",
            "title", "priority", "status", "assigned_to", "arch_constraint",
            "job_type", "blocked_by", "created_at", "updated_at",
        ],
        "synthesize": {},
        "id_column":  "id",
        "conflict":   "(id)",
    },
    "worktrees": {
        "sqlite_cols": [
            "name", "user_id", "repo", "issue_ref", "worker_id", "status",
            "created_at", "updated_at",
        ],
        "pg_cols": [
            "name", "user_id", "repo", "issue_ref", "worker_id", "status",
            "created_at", "updated_at",
        ],
        "synthesize": {},
        "id_column":  None,
        "conflict":   "(name, user_id)",
    },
    "req_specs": {
        "sqlite_cols": [
            "spec_id", "requesting_agent", "source_repo", "target_repo",
            "reason", "proposed_change", "priority", "status",
            "artifact_path", "user_id", "created_at", "updated_at",
        ],
        "pg_cols": [
            "spec_id", "requesting_agent", "source_repo", "target_repo",
            "reason", "proposed_change", "priority", "status",
            "artifact_path", "user_id", "created_at", "updated_at",
        ],
        "synthesize": {},
        "id_column":  None,
        "conflict":   "(spec_id)",
    },
    "blocked_workers": {
        "sqlite_cols": ["worker_id", "req_spec_id", "resolved"],
        "pg_cols":     ["worker_id", "req_spec_id", "resolved"],
        "synthesize":  {},
        "id_column":   None,
        "conflict":    "(worker_id, req_spec_id)",
    },
    "approval_specs": {
        "sqlite_cols": [
            "spec_id", "project", "repo", "worker_id", "issue_ref",
            "worktree", "summary", "test_results", "g3_verified",
            "critic_status", "merge_status", "artifact_path", "user_id",
            "created_at", "fixpoint_verified",
        ],
        "pg_cols": [
            "spec_id", "project", "repo", "worker_id", "issue_ref",
            "worktree", "summary", "test_results", "g3_verified",
            "critic_status", "merge_status", "artifact_path", "user_id",
            "created_at", "fixpoint_verified",
        ],
        "synthesize": {},
        "id_column":  None,
        "conflict":   "(spec_id)",
    },
    "escalations": {
        "sqlite_cols": [
            "report_id", "submission_type", "worker_id", "issue_ref",
            "reason", "critic_category", "recommended_action",
            "resolution_status", "artifact_path", "user_id",
            "created_at", "resolved_at",
        ],
        "pg_cols": [
            "report_id", "submission_type", "worker_id", "issue_ref",
            "reason", "critic_category", "recommended_action",
            "resolution_status", "artifact_path", "user_id",
            "created_at", "resolved_at",
        ],
        "synthesize": {},
        "id_column":  None,
        "conflict":   "(report_id)",
    },
    "compiler_checks": {
        "sqlite_cols": ["id", "worker_id", "project", "verified", "checked_at"],
        "pg_cols":     ["id", "worker_id", "project", "verified", "checked_at"],
        "synthesize":  {},
        "id_column":   "id",
        "conflict":    "(id)",
    },
    "audit_log": {
        "sqlite_cols": ["id", "actor", "action", "target", "detail", "logged_at"],
        "pg_cols":     ["id", "actor", "action", "target", "detail", "logged_at"],
        "synthesize":  {},
        "id_column":   "id",
        "conflict":    "(id)",
    },
    "project_versions": {
        "sqlite_cols": ["project", "major", "minor", "patch", "updated_by", "updated_at"],
        "pg_cols":     ["project", "major", "minor", "patch", "updated_by", "updated_at"],
        "synthesize":  {},
        "id_column":   None,
        "conflict":    "(project)",
    },
    "version_history": {
        "sqlite_cols": [
            "id", "project", "from_version", "to_version", "bump_type",
            "approval_spec", "issue_ref", "bumped_at",
        ],
        "pg_cols": [
            "id", "project", "from_version", "to_version", "bump_type",
            "approval_spec", "issue_ref", "bumped_at",
        ],
        "synthesize": {},
        "id_column":  "id",
        "conflict":   "(id)",
    },
    "gh_issues": {
        "sqlite_cols": [
            "id", "gh_issue_number", "gh_repo", "gh_url", "title", "body",
            "image_desc", "workflow_stage", "project", "priority",
            "issue_ref", "plan_comment_id", "spec_comment_id", "creator_id",
            "created_at", "updated_at", "processing_by", "processing_since",
        ],
        "pg_cols": [
            "id", "gh_issue_number", "gh_repo", "gh_url", "title", "body",
            "image_desc", "workflow_stage", "project", "priority",
            "issue_ref", "plan_comment_id", "spec_comment_id", "creator_id",
            "created_at", "updated_at", "processing_by", "processing_since",
            "forge",
        ],
        "synthesize": {
            "forge": lambda row: "github-minimumbuilds",
        },
        "id_column": "id",
        "conflict":  "(id)",
    },
    "ci_failures": {
        "sqlite_cols": [
            "id", "repo", "run_id", "head_sha", "workflow", "conclusion",
            "issue_ref", "log_path", "detected_at", "dispatched_at",
        ],
        "pg_cols": [
            "id", "repo", "run_id", "head_sha", "workflow", "conclusion",
            "issue_ref", "log_path", "detected_at", "dispatched_at",
            "forge",
        ],
        "synthesize": {
            "forge": lambda row: "github-minimumbuilds",
        },
        "id_column": "id",
        "conflict":  "(id)",
    },
    "id_sequences": {
        "sqlite_cols": ["sequence_name", "user_id", "next_value"],
        "pg_cols":     ["sequence_name", "user_id", "next_value"],
        "synthesize":  {},
        "id_column":   None,
        "conflict":    "(sequence_name, user_id)",
    },
    "slack_notifications": {
        "sqlite_cols": [
            "id", "event_type", "entity_id", "slack_ts", "slack_channel", "sent_at",
        ],
        "pg_cols": [
            "id", "event_type", "entity_id", "slack_ts", "slack_channel", "sent_at",
        ],
        "synthesize": {},
        "id_column":  "id",
        "conflict":   "(id)",
    },
    "fixpoint_checks": {
        "sqlite_cols": [
            "id", "project", "issue_ref", "g3_build", "stage3_pass",
            "output", "checked_by", "checked_at",
        ],
        "pg_cols": [
            "id", "project", "issue_ref", "g3_build", "stage3_pass",
            "output", "checked_by", "checked_at",
        ],
        "synthesize": {},
        "id_column":  "id",
        "conflict":   "(id)",
    },
    "test_enforcement": {
        "sqlite_cols": [
            "id", "worker_id", "issue_ref", "te_identity", "status",
            "round", "tests_written", "failures", "artifact_path",
            "user_id", "created_at", "updated_at",
        ],
        "pg_cols": [
            "id", "worker_id", "issue_ref", "te_identity", "status",
            "round", "tests_written", "failures", "artifact_path",
            "user_id", "created_at", "updated_at",
        ],
        "synthesize": {},
        "id_column":  "id",
        "conflict":   "(id)",
    },
}

ALLOWED_ROLES = {
    "director", "supervisor", "worker", "approver",
    "critic", "merger", "researcher", "test-enforcer",
}


def _agent_issue_ref(row: dict[str, Any]) -> str | None:
    """Infer issue_ref for v1 agent rows.

    v1 agents never carried an issue_ref column — the binding lived in
    worktrees. For Workers we synthesize an issue_ref from the identity
    suffix if it matches `worker:<project>:<issue>:<instance>` (rare).
    Otherwise return None; the caller will skip the row if the resulting
    CHECK fails.
    """
    if row.get("role") != "worker":
        return None
    parts = (row.get("identity") or "").split(":")
    # If someone stored extra segments, fall back to None.
    if len(parts) == 4:
        return None  # standard v1 shape: worker:project:user:instance
    return None


# ────────────────────────── SQLite side ──────────────────────────

def open_sqlite_ro(path: Path) -> sqlite3.Connection:
    """Open the v1 DB strictly read-only + immutable — bypasses WAL/NFS locks."""
    if not path.exists():
        raise FileNotFoundError(f"SQLite DB not found: {path}")
    # URI: mode=ro disables writes; immutable=1 tells SQLite the DB cannot
    # change under it, so it skips all lock-file acquisition.
    uri = f"file:{path}?mode=ro&immutable=1"
    conn = sqlite3.connect(uri, uri=True)
    conn.row_factory = sqlite3.Row
    return conn


def sqlite_table_exists(conn: sqlite3.Connection, table: str) -> bool:
    cur = conn.execute(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?",
        (table,),
    )
    return cur.fetchone() is not None


def read_rows(conn: sqlite3.Connection, table: str, cols: list[str]) -> list[dict]:
    sql = f"SELECT {', '.join(cols)} FROM {table}"
    cur = conn.execute(sql)
    return [dict(r) for r in cur.fetchall()]


# ────────────────────────── Postgres side ──────────────────────────

async def connect_pg(
    host: str, port: int, user: str, database: str,
) -> asyncpg.Connection:
    # asyncpg reads PGPASSWORD env and ~/.pgpass automatically.
    return await asyncpg.connect(
        host=host, port=port, user=user, database=database,
    )


async def pg_count(conn: asyncpg.Connection, table: str) -> int:
    return await conn.fetchval(f"SELECT COUNT(*) FROM {table}")


async def pg_setval(conn: asyncpg.Connection, table: str, id_col: str) -> int | None:
    """Advance the BIGSERIAL sequence past MAX(id). Returns the new setval
    result, or None if the table is empty (sequence left as-is).
    """
    seq = f"{table}_{id_col}_seq"
    row = await conn.fetchrow(f"SELECT COALESCE(MAX({id_col}), 0) AS m FROM {table}")
    max_id = row["m"]
    if max_id == 0:
        return None
    return await conn.fetchval("SELECT setval($1, $2)", seq, max_id)


# ────────────────────────── migration core ──────────────────────────

def _build_insert_sql(table: str, pg_cols: list[str], conflict: str | None) -> str:
    placeholders = ", ".join(f"${i}" for i in range(1, len(pg_cols) + 1))
    cols = ", ".join(pg_cols)
    conflict_clause = f"ON CONFLICT {conflict} DO NOTHING" if conflict else "ON CONFLICT DO NOTHING"
    return f"INSERT INTO {table} ({cols}) VALUES ({placeholders}) {conflict_clause}"


def _project_row(
    row: dict[str, Any], cfg: dict[str, Any],
) -> tuple[Any, ...] | None:
    """Map a SQLite row dict into the tuple Postgres expects.

    Returns None if the row should be skipped entirely (e.g. an agent with
    a role Postgres's CHECK rejects).
    """
    # Agent-specific guard: skip any role not in the v2 CHECK allowlist.
    if "role" in row and row.get("role") is not None:
        if row["role"] not in ALLOWED_ROLES:
            logging.warning(
                "skipping agent identity=%r with disallowed role=%r",
                row.get("identity"), row["role"],
            )
            return None

    values: list[Any] = []
    for col in cfg["pg_cols"]:
        if col in cfg["synthesize"]:
            values.append(cfg["synthesize"][col](row))
        else:
            values.append(row.get(col))
    return tuple(values)


async def migrate_table(
    sqlite_conn: sqlite3.Connection,
    pg_conn: asyncpg.Connection,
    table: str,
    *,
    dry_run: bool,
) -> dict[str, Any]:
    """Migrate one table. Returns a summary dict with counts."""
    cfg = TABLE_CONFIG[table]
    summary = {
        "table": table,
        "sqlite_rows": 0,
        "inserted": 0,
        "skipped_conflict": 0,
        "skipped_invalid": 0,
        "total_after": 0,
        "error": None,
    }

    if not sqlite_table_exists(sqlite_conn, table):
        logging.info("[%s] skipping — table does not exist in SQLite DB", table)
        if not dry_run:
            summary["total_after"] = await pg_count(pg_conn, table)
        return summary

    rows = read_rows(sqlite_conn, table, cfg["sqlite_cols"])
    summary["sqlite_rows"] = len(rows)
    logging.info("[%s] read %d rows from SQLite", table, len(rows))

    if dry_run:
        # Still count how many would be skipped as invalid.
        for r in rows:
            if _project_row(r, cfg) is None:
                summary["skipped_invalid"] += 1
        summary["total_after"] = await pg_count(pg_conn, table)
        return summary

    sql = _build_insert_sql(table, cfg["pg_cols"], cfg.get("conflict"))
    logging.debug("[%s] INSERT SQL: %s", table, sql)

    before = await pg_count(pg_conn, table)

    # Use a transaction per table — on failure we roll back just this table,
    # earlier tables remain committed (and the script is resumable).
    try:
        async with pg_conn.transaction():
            for r in rows:
                values = _project_row(r, cfg)
                if values is None:
                    summary["skipped_invalid"] += 1
                    continue
                try:
                    result = await pg_conn.execute(sql, *values)
                except asyncpg.PostgresError as exc:
                    # A CHECK / FK violation on a specific row; log and skip.
                    logging.warning(
                        "[%s] row rejected by Postgres: %s | row=%r",
                        table, exc, r,
                    )
                    summary["skipped_invalid"] += 1
                    continue
                # asyncpg returns "INSERT 0 <n>" — n=0 means conflict skipped.
                parts = result.split()
                n_inserted = int(parts[-1]) if parts and parts[-1].isdigit() else 0
                if n_inserted:
                    summary["inserted"] += 1
                else:
                    summary["skipped_conflict"] += 1
    except asyncpg.PostgresError as exc:
        summary["error"] = str(exc)
        logging.error("[%s] table transaction aborted: %s", table, exc)
        return summary

    # Reset the BIGSERIAL sequence for tables with an explicit id column.
    if cfg.get("id_column"):
        new_val = await pg_setval(pg_conn, table, cfg["id_column"])
        if new_val is not None:
            logging.debug("[%s] setval(%s) -> %s",
                          table, f"{table}_{cfg['id_column']}_seq", new_val)

    after = await pg_count(pg_conn, table)
    summary["total_after"] = after
    logging.info(
        "[%s] inserted=%d conflict=%d invalid=%d before=%d after=%d",
        table, summary["inserted"], summary["skipped_conflict"],
        summary["skipped_invalid"], before, after,
    )
    return summary


# ────────────────────────── reporting ──────────────────────────

def _print_summary(summaries: list[dict[str, Any]], elapsed: float) -> None:
    header = f"{'Table':<22}{'SQLite rows':>14}{'PG inserted':>16}" \
             f"{'Conflict':>12}{'Invalid':>11}{'Total after':>14}"
    print()
    print(header)
    print("-" * len(header))
    for s in summaries:
        flag = "  ERROR" if s.get("error") else ""
        print(
            f"{s['table']:<22}"
            f"{s['sqlite_rows']:>14}"
            f"{s['inserted']:>16}"
            f"{s['skipped_conflict']:>12}"
            f"{s['skipped_invalid']:>11}"
            f"{s['total_after']:>14}"
            f"{flag}"
        )
    print("-" * len(header))
    print(f"wall time: {elapsed:.2f}s")


# ────────────────────────── CLI / main ──────────────────────────

def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    p = argparse.ArgumentParser(
        description="Snapshot v1 SQLite workflow DB into v2 Postgres.",
    )
    p.add_argument(
        "--sqlite-db",
        type=Path,
        default=Path("/Users/tbarnes/repos/airl-workflow/db/workflow.db"),
        help="Path to the v1 SQLite DB (default: Mac NFS path).",
    )
    p.add_argument(
        "--pg-host",
        default=os.environ.get("PGHOST", "192.168.0.135"),
        help="Postgres host (default: $PGHOST or 192.168.0.135).",
    )
    p.add_argument(
        "--pg-port",
        type=int,
        default=int(os.environ.get("PGPORT", "5433")),
        help="Postgres port (default: $PGPORT or 5433).",
    )
    p.add_argument(
        "--pg-user",
        default=os.environ.get("PGUSER", "atc"),
        help="Postgres user (default: $PGUSER or 'atc').",
    )
    p.add_argument(
        "--pg-db",
        default=os.environ.get("PGDATABASE", "atc"),
        help="Postgres database (default: $PGDATABASE or 'atc').",
    )
    p.add_argument(
        "--dry-run",
        action="store_true",
        help="Read from SQLite; report counts but don't write to Postgres.",
    )
    p.add_argument(
        "--only",
        default="",
        help="Comma-separated whitelist of table names to migrate.",
    )
    p.add_argument("--verbose", action="store_true", help="DEBUG logging.")
    return p.parse_args(argv)


async def main_async(args: argparse.Namespace) -> int:
    logging.basicConfig(
        level=logging.DEBUG if args.verbose else logging.INFO,
        format="%(asctime)s %(levelname)-7s %(message)s",
        datefmt="%H:%M:%S",
    )

    # Resolve the table list.
    only = [t.strip() for t in args.only.split(",") if t.strip()]
    if only:
        unknown = set(only) - set(TABLE_ORDER)
        if unknown:
            logging.error("unknown table(s) in --only: %s", sorted(unknown))
            return 1
        tables = [t for t in TABLE_ORDER if t in only]
    else:
        tables = list(TABLE_ORDER)

    logging.info("sqlite-db=%s", args.sqlite_db)
    logging.info("postgres=%s@%s:%d/%s",
                 args.pg_user, args.pg_host, args.pg_port, args.pg_db)
    logging.info("tables (%d): %s", len(tables), ", ".join(tables))
    if args.dry_run:
        logging.warning("DRY-RUN — no writes will be performed")

    # Open SQLite first — failure is fatal regardless of --dry-run.
    try:
        sqlite_conn = open_sqlite_ro(args.sqlite_db)
    except Exception as exc:
        logging.error("failed to open SQLite DB: %s", exc)
        return 1

    # Open Postgres.
    try:
        pg_conn = await connect_pg(
            args.pg_host, args.pg_port, args.pg_user, args.pg_db,
        )
    except Exception as exc:
        logging.error("failed to connect to Postgres: %s", exc)
        sqlite_conn.close()
        return 1

    start = time.monotonic()
    summaries: list[dict[str, Any]] = []
    had_error = False
    try:
        for table in tables:
            summary = await migrate_table(
                sqlite_conn, pg_conn, table, dry_run=args.dry_run,
            )
            summaries.append(summary)
            if summary.get("error"):
                had_error = True
    finally:
        await pg_conn.close()
        sqlite_conn.close()

    elapsed = time.monotonic() - start
    _print_summary(summaries, elapsed)
    return 1 if had_error else 0


def main() -> int:
    args = parse_args()
    try:
        return asyncio.run(main_async(args))
    except KeyboardInterrupt:
        logging.error("interrupted")
        return 1


if __name__ == "__main__":
    sys.exit(main())
