"""Postgres connection pool for ATC."""

import os

import asyncpg


async def create_pool() -> asyncpg.Pool:
    return await asyncpg.create_pool(
        host=os.environ.get("PGHOST", "127.0.0.1"),
        port=int(os.environ.get("PGPORT", "5433")),
        user=os.environ.get("PGUSER", "atc"),
        password=os.environ.get("PGPASSWORD"),
        database=os.environ.get("PGDATABASE", "atc"),
        min_size=2,
        max_size=16,
        command_timeout=30,
    )
