"""Tests for the Phase 2 agent registration + tree tools.

Covers the bug fixes for issue-v2-agent-tree-visibility:
  • `_tree_impl` CTE must not raise "column reference 'status' is ambiguous"
    when `active_only=True` — the filter gets applied to both the seed
    SELECT (unqualified `agents` row) and the recursive SELECT (which also
    joins the CTE `tree`, so `status` must be qualified as `a.status`).
  • `_register_*_impl` must UPSERT on identity so that re-registering the
    same identity after unregister (which left an idle row behind) succeeds
    instead of raising UniqueViolationError. The partial unique indexes
    still reject a *different* active agent trying to claim the same
    project / (issue_ref, chunk_id) slot.

These tests are DB-backed. The entire module skips cleanly unless
`ATC_TEST_DB=1` is set — matching the pattern used by
`test_mint_child_token.py` and `test_auth_resolver.py`.
"""

from __future__ import annotations

import os
import uuid

import pytest

# Skip the entire module cleanly if the DB fixture isn't opted into.
if os.environ.get("ATC_TEST_DB") != "1":
    pytest.skip(
        "ATC_TEST_DB=1 not set; skipping DB-backed agents registration tests",
        allow_module_level=True,
    )

import asyncpg  # noqa: E402

from atc.tools.agents import (  # noqa: E402
    _register_researcher_impl,
    _register_supervisor_impl,
    _register_test_enforcer_impl,
    _register_worker_impl,
    _tree_impl,
)

# pytest-asyncio auto-mode is enabled via pyproject.toml.


# ────────────────────────── fixtures ──────────────────────────


@pytest.fixture
async def pool():
    """Yield an asyncpg pool, or skip if no test DB is configured."""
    p = await asyncpg.create_pool(
        host=os.environ.get("PGHOST", "127.0.0.1"),
        port=int(os.environ.get("PGPORT", "5433")),
        user=os.environ.get("PGUSER", "atc"),
        password=os.environ.get("PGPASSWORD"),
        database=os.environ.get("PGDATABASE", "atc"),
        min_size=1,
        max_size=4,
        command_timeout=10,
    )
    try:
        yield p
    finally:
        await p.close()


@pytest.fixture
async def cleanup_agents(pool):
    """Yield a list for tests to append identities they insert; delete on teardown.

    Order matters: children must be deleted before their parent (the
    self-referencing FK on parent_identity is DEFERRABLE INITIALLY IMMEDIATE).
    We delete in reverse insertion order, which is the natural leaf-to-root
    order for how the tests build their trees.
    """
    inserted: list[str] = []
    yield inserted
    if inserted:
        async with pool.acquire() as conn:
            # Also clear any audit_log / ephemeral_tokens rows that
            # _unregister-style cleanups may leave referencing these.
            for ident in reversed(inserted):
                await conn.execute(
                    "DELETE FROM ephemeral_tokens WHERE identity = $1;", ident,
                )
                await conn.execute(
                    "DELETE FROM audit_log WHERE target = $1 OR actor = $1;", ident,
                )
            # Reverse-order delete so parents don't block on child FKs.
            for ident in reversed(inserted):
                await conn.execute(
                    "DELETE FROM agents WHERE identity = $1;", ident,
                )


def _uniq(prefix: str) -> str:
    return f"{prefix}-{uuid.uuid4().hex[:10]}"


async def _seed_director(pool, identity: str) -> None:
    """Insert a minimal Director row directly — the caller of the impls
    must reference an existing director identity via parent_identity FK."""
    async with pool.acquire() as conn:
        await conn.execute(
            """
            INSERT INTO agents (identity, user_id, role, status,
                                heartbeat_at, created_at, updated_at)
            VALUES ($1, 'default', 'director', 'active',
                    datetime_now(), datetime_now(), datetime_now())
            ON CONFLICT (identity) DO UPDATE SET status='active',
                heartbeat_at=datetime_now(), updated_at=datetime_now();
            """,
            identity,
        )


async def _set_idle(pool, identity: str) -> None:
    async with pool.acquire() as conn:
        await conn.execute(
            "UPDATE agents SET status='idle', updated_at=datetime_now() "
            "WHERE identity = $1;",
            identity,
        )


# ────────────────────────── _tree_impl ──────────────────────────


async def test_tree_impl_recursive_no_ambiguity(pool, cleanup_agents):
    """Build director → supervisor → worker; call `_tree_impl` with the
    default `active_only=True`. Before the fix, this raised:

        UndefinedColumnError: column reference "status" is ambiguous

    because the WHERE clause of the recursive branch referred to bare
    `status` while both `agents a` and `tree t` had a `status` column.
    After the fix the CTE filter is split into seed_filter / recur_filter
    and the query returns the full 3-node chain.
    """
    director = _uniq("director:workflow:testuser")
    supervisor = _uniq("supervisor:atc:testuser")
    worker = _uniq("worker:atc:testuser")
    issue = _uniq("ISSUE")
    project = _uniq("proj")

    await _seed_director(pool, director)
    cleanup_agents.append(director)

    await _register_supervisor_impl(
        pool, caller_identity=director,
        identity=supervisor, project=project,
    )
    cleanup_agents.append(supervisor)

    await _register_worker_impl(
        pool, caller_identity=supervisor,
        identity=worker, project=project, issue_ref=issue, chunk_id="0",
    )
    cleanup_agents.append(worker)

    tree = await _tree_impl(pool, root_identity=director, active_only=True)

    identities = {row["identity"] for row in tree["agents"]}
    assert director in identities
    assert supervisor in identities
    assert worker in identities
    assert tree["count"] == 3


async def test_tree_impl_active_false_includes_idle(pool, cleanup_agents):
    """Sanity check the other branch of the filter split: with
    `active_only=False`, both filters are empty strings and the query
    should still be syntactically valid and include idle rows."""
    director = _uniq("director:workflow:testuser")
    supervisor = _uniq("supervisor:atc:testuser")
    project = _uniq("proj")

    await _seed_director(pool, director)
    cleanup_agents.append(director)

    await _register_supervisor_impl(
        pool, caller_identity=director,
        identity=supervisor, project=project,
    )
    cleanup_agents.append(supervisor)

    await _set_idle(pool, supervisor)

    tree_active = await _tree_impl(pool, root_identity=director, active_only=True)
    assert supervisor not in {r["identity"] for r in tree_active["agents"]}

    tree_all = await _tree_impl(pool, root_identity=director, active_only=False)
    assert supervisor in {r["identity"] for r in tree_all["agents"]}


# ────────────────────────── register_supervisor ──────────────────────────


async def test_register_supervisor_reactivates_idle(pool, cleanup_agents):
    """Register → unregister (leaves row as idle) → register same identity
    again. Pre-fix this raised UniqueViolationError on the identity PK.
    Post-fix the UPSERT flips the row back to `active`."""
    director = _uniq("director:workflow:testuser")
    supervisor = _uniq("supervisor:atc:testuser")
    project = _uniq("proj")

    await _seed_director(pool, director)
    cleanup_agents.append(director)

    first = await _register_supervisor_impl(
        pool, caller_identity=director, identity=supervisor, project=project,
    )
    cleanup_agents.append(supervisor)
    assert first["status"] == "active"

    await _set_idle(pool, supervisor)

    # Same identity, same project — must succeed (UPSERT), not raise.
    second = await _register_supervisor_impl(
        pool, caller_identity=director, identity=supervisor, project=project,
    )
    assert second["status"] == "active"
    assert second["identity"] == supervisor


async def test_register_supervisor_rejects_concurrent_active(pool, cleanup_agents):
    """Sup A owns project; sup B (different identity) tries same project
    while A is still active → the partial unique index
    `uq_active_supervisor_per_project` fires, the handler surfaces a
    ValueError whose message contains A's identity (not `None`)."""
    director = _uniq("director:workflow:testuser")
    sup_a = _uniq("supervisor:atc:testuser-a")
    sup_b = _uniq("supervisor:atc:testuser-b")
    project = _uniq("proj")

    await _seed_director(pool, director)
    cleanup_agents.append(director)

    await _register_supervisor_impl(
        pool, caller_identity=director, identity=sup_a, project=project,
    )
    cleanup_agents.append(sup_a)

    with pytest.raises(ValueError) as excinfo:
        await _register_supervisor_impl(
            pool, caller_identity=director, identity=sup_b, project=project,
        )
    # sup_b was never successfully inserted, so no cleanup append needed.
    msg = str(excinfo.value)
    assert sup_a in msg, f"expected existing owner {sup_a!r} in message, got: {msg}"
    assert "None" not in msg, (
        f"pre-fix regression: owner was resolved as None — got: {msg}"
    )


# ────────────────────────── register_worker ──────────────────────────


async def test_register_worker_reactivates_idle(pool, cleanup_agents):
    """Worker re-registration with the same identity after unregister must
    succeed via UPSERT — no UniqueViolationError."""
    director = _uniq("director:workflow:testuser")
    supervisor = _uniq("supervisor:atc:testuser")
    worker = _uniq("worker:atc:testuser")
    project = _uniq("proj")
    issue = _uniq("ISSUE")

    await _seed_director(pool, director)
    cleanup_agents.append(director)

    await _register_supervisor_impl(
        pool, caller_identity=director, identity=supervisor, project=project,
    )
    cleanup_agents.append(supervisor)

    first = await _register_worker_impl(
        pool, caller_identity=supervisor,
        identity=worker, project=project, issue_ref=issue, chunk_id="0",
    )
    cleanup_agents.append(worker)
    assert first["status"] == "active"

    await _set_idle(pool, worker)

    second = await _register_worker_impl(
        pool, caller_identity=supervisor,
        identity=worker, project=project, issue_ref=issue, chunk_id="0",
    )
    assert second["status"] == "active"
    assert second["identity"] == worker


async def test_register_worker_rejects_concurrent_chunk_owner(pool, cleanup_agents):
    """Worker A holds (issue, chunk=0); worker B (different identity) tries
    same (issue, chunk=0) → ValueError whose message names A, not None."""
    director = _uniq("director:workflow:testuser")
    supervisor = _uniq("supervisor:atc:testuser")
    worker_a = _uniq("worker:atc:testuser-a")
    worker_b = _uniq("worker:atc:testuser-b")
    project = _uniq("proj")
    issue = _uniq("ISSUE")

    await _seed_director(pool, director)
    cleanup_agents.append(director)

    await _register_supervisor_impl(
        pool, caller_identity=director, identity=supervisor, project=project,
    )
    cleanup_agents.append(supervisor)

    await _register_worker_impl(
        pool, caller_identity=supervisor,
        identity=worker_a, project=project, issue_ref=issue, chunk_id="0",
    )
    cleanup_agents.append(worker_a)

    with pytest.raises(ValueError) as excinfo:
        await _register_worker_impl(
            pool, caller_identity=supervisor,
            identity=worker_b, project=project, issue_ref=issue, chunk_id="0",
        )
    msg = str(excinfo.value)
    assert worker_a in msg, f"expected existing owner {worker_a!r} in message, got: {msg}"
    assert "None" not in msg


# ────────────────────────── register_researcher ──────────────────────────


async def test_register_researcher_reactivates_idle(pool, cleanup_agents):
    """Researcher re-registration with the same identity after unregister
    must succeed via UPSERT."""
    director = _uniq("director:workflow:testuser")
    researcher = _uniq("researcher:ecosystem:testuser")

    await _seed_director(pool, director)
    cleanup_agents.append(director)

    first = await _register_researcher_impl(
        pool, caller_identity=director, identity=researcher,
    )
    cleanup_agents.append(researcher)
    assert first["status"] == "active"

    await _set_idle(pool, researcher)

    second = await _register_researcher_impl(
        pool, caller_identity=director, identity=researcher,
    )
    assert second["status"] == "active"
    assert second["identity"] == researcher


# ────────────────────────── register_test_enforcer ──────────────────────────


async def test_register_test_enforcer_reactivates_idle(pool, cleanup_agents):
    """Test-enforcer re-registration with the same identity after unregister
    must succeed via UPSERT."""
    director = _uniq("director:workflow:testuser")
    supervisor = _uniq("supervisor:atc:testuser")
    worker = _uniq("worker:atc:testuser")
    enforcer = _uniq("test-enforcer:atc:testuser")
    project = _uniq("proj")
    issue = _uniq("ISSUE")

    await _seed_director(pool, director)
    cleanup_agents.append(director)

    await _register_supervisor_impl(
        pool, caller_identity=director, identity=supervisor, project=project,
    )
    cleanup_agents.append(supervisor)

    await _register_worker_impl(
        pool, caller_identity=supervisor,
        identity=worker, project=project, issue_ref=issue, chunk_id="0",
    )
    cleanup_agents.append(worker)

    first = await _register_test_enforcer_impl(
        pool, caller_identity=supervisor,
        identity=enforcer, worker_id=worker, issue_ref=issue,
    )
    cleanup_agents.append(enforcer)
    assert first["status"] == "active"
    assert first["worker_id"] == worker

    await _set_idle(pool, enforcer)

    second = await _register_test_enforcer_impl(
        pool, caller_identity=supervisor,
        identity=enforcer, worker_id=worker, issue_ref=issue,
    )
    assert second["status"] == "active"
    assert second["identity"] == enforcer
