# Supervisor Spawn Enforcement — prevent Agent-subagent supervisors

**Date:** 2026-04-18
**Scope:** airl-workflow (Director/Supervisor lifecycle)
**Status:** Proposal
**Related:** `agents/director-v2.md` §"Spawning a Supervisor"

## Problem

On 2026-04-18 the operator observed two Supervisor entries for the same
project (`supervisor-airl-workflow` and `supervisor-airl-workflow-2`,
both on `issue-atc-merge-closes-queue-row`) in team
`the-cube-3621707`. Both were spawned as **Claude Code team subagents**
via `Agent(team_name=..., subagent_type=supervisor)`, contrary to the
v2 protocol which requires `scripts/spawn-supervisor.sh` launched with
a minted ephemeral `ATC_CHILD_TOKEN`.

Consequences observed:

1. **Workflow violation — two supervisors on one project.** The "one
   Supervisor active per project" invariant (from `CLAUDE.md`
   Constraints) was broken. The second subagent was spawned because
   the first got stuck, but the first was not torn down.
2. **Token role mismatch.** Subagents spawned via `Agent` inherit the
   parent's MCP bearer token, so their ATC role is `director` — any
   `mcp__atc__claim_issue` or `register_supervisor` call would either
   be rejected (role-gated) or succeed but under the wrong identity.
3. **Ghost entries.** After the tmux session ended (or the processes
   died/were killed), the team config JSON still listed both members
   as `isActive: true`. Session-start health checks continued warning
   about them long after their processes were gone.
4. **Time lost to confusion.** The Director (pre-compaction) pivoted
   to "implement directly" (Option A) and produced three feature
   branches itself (`ba763c8`, `c2b24ec`, `1c0adb4`) without cleaning
   up the orphaned subagents. Next session's operator saw the ghosts
   and had to dig through team configs to diagnose.

This is the same class of mistake that `feedback_dispatch_pattern.md`
warned against — but the old memory still reads "TeamCreate then
Agent(team_name)" which was the v1 pattern. v2 explicitly bans that
flow for Supervisors. The guidance conflict is itself part of the
problem.

## Root cause

Three layers fail open:

| Layer | Current state | Gap |
|-------|--------------|-----|
| Docs | `director-v2.md` bans `Agent(team_name=...)` for Supervisors | Advisory text only |
| Memory | `feedback_dispatch_pattern.md` still documents the v1 pattern | Contradicts v2 docs; needs rewrite or deletion |
| Runtime | Nothing prevents a Director session from calling `Agent(subagent_type=supervisor)` or `Agent(team_name=...)` with a supervisor prompt | No structural enforcement |
| ATC | `register_supervisor` accepts any bearer whose role is `supervisor` — but a Director's token has role `director`, so the MCP call would actually fail with a role mismatch. The Director in practice pre-registers the supervisor row itself before spawning, so this gate never fires against the subagent. | Not enforced at the spawn boundary |

## Required pattern (restated for clarity)

The only legal flow to launch a Supervisor from a Director session:

```
mcp__atc__register_supervisor(identity=..., project=...)
mcp__atc__mint_child_token(parent_identity=DIRECTOR_ID,
                           target_identity=...,
                           target_role="supervisor",
                           ttl_seconds=14400)
ATC_CHILD_TOKEN=<token> DIRECTOR_ID=$DIRECTOR_ID \
  bash scripts/spawn-supervisor.sh <identity> <project> <issue_ref> <prompt.md>
```

Worker launches from a Supervisor follow the same shape via
`scripts/spawn-worker.sh`.

**Forbidden:**

- `Agent(subagent_type="supervisor", ...)`
- `Agent(team_name=$TEAM, name="supervisor-*", ...)`
- Any team-config member with `agentType: "supervisor"`

## Proposed enforcement

Three independent layers, each strengthening the next. Ship in order;
each is independently useful.

### Layer 1 — PreToolUse hook on Agent

Add a hook (`scripts/hooks/pretool-block-supervisor-subagents.sh`)
wired into the repo's `.claude/settings.local.json` that inspects the
`Agent` tool input and rejects calls matching any of:

- `subagent_type == "supervisor"`
- `name` starts with `supervisor-` or `supervisor:` (case-insensitive)
- `prompt` contains the phrase "You are the Supervisor" within the
  first ~200 lines (cheap check; avoids accidental matches in summary
  text)

The hook returns a `decision: "deny"` JSON payload with a pointer to
`docs/specs/2026-04-18-supervisor-spawn-enforcement.md` §"Required
pattern" so the violating Director sees the fix inline.

Scope: this hook only fires in repos where it's registered — keeps it
airl-workflow-specific without affecting unrelated projects.

### Layer 2 — ATC-side token type check

Tighten `register_supervisor` in `atc/src/atc/tools/supervisors.py`:

- If `caller.role == "director"` AND the bearer token's source is
  `role_token` (not `ephemeral`), the Director is registering the
  Supervisor row before minting the child token — **allowed**, this is
  the expected pre-registration step.
- If `caller.role == "supervisor"`, reject — Supervisors don't
  register themselves; the Director does.
- If `caller.role == "director"` AND the bearer is `ephemeral`, reject —
  a Director child token should never be calling `register_supervisor`
  (indicates a misconfigured spawn chain).

Separately: `claim_issue` already requires `role == "supervisor"`. If a
subagent inheriting the Director's bearer tries to claim, it fails
with role-mismatch — that's the existing backstop and it worked in
practice; keep it.

### Layer 3 — Session-start audit

Extend the existing session-start health check
(`scripts/sessionstart-health.sh` or equivalent) to:

1. Scan `~/.claude/teams/*/config.json` for members with
   `agentType: "supervisor"`.
2. For each match, check `isActive: true` against actual process
   liveness (does the `tmuxPaneId` exist? is there a matching
   `claude` PID?).
3. If the entry is ghost (active flag but no process), print a
   WARN with the exact cleanup command:
   ```
   jq 'del(.members[] | select(.name == "<ghost-name>"))' \
     ~/.claude/teams/<team>/config.json > /tmp/patch.json \
     && mv /tmp/patch.json ~/.claude/teams/<team>/config.json
   ```
4. If the team member has `agentType: "supervisor"` **and** the
   process is alive — this is an active violation. Print an ERROR
   with the spec link and don't auto-clean (operator must decide).

Layer 3 is the slowest to ship but the most valuable over time: it
converts ghost-supervisor confusion from a ~20-minute investigation
into a one-line cleanup prompt.

## Memory hygiene (must ship before Layer 1)

`feedback_dispatch_pattern.md` — currently: *"Director must TeamCreate
then Agent(team_name), never plain Agent for Supervisors"*. This is
v1 guidance and directly contradicts v2. Rewrite or delete:

- **Rewrite option:** "Director must use `scripts/spawn-supervisor.sh`
  with a minted `ATC_CHILD_TOKEN`; never `Agent(team_name=...)`.
  Why: Agent subagents inherit the Director's bearer token and fail
  role-gated ATC calls (and break the one-supervisor-per-project
  invariant). How to apply: every Supervisor launch this session."
- **Delete option:** Simpler — just remove the stale memory. The v2
  rule is already in `agents/director-v2.md` and this spec.

Pick one before Layer 1 ships, otherwise the Layer 1 hook will deny
actions the memory tells the Director to take.

## Detection today (manual, for operator use until Layer 3 lands)

```bash
# List ghost supervisors across all teams:
for d in ~/.claude/teams/*/; do
  jq -r --arg t "$d" '.members[] | select(.agentType == "supervisor") |
    "\($t | rtrimstr("/") | split("/") | last)\t\(.name)\t\(.isActive)\t\(.tmuxPaneId)"' \
    "$d/config.json" 2>/dev/null
done

# For each ghost, check if the pane still exists:
tmux list-panes -a -F '%#{pane_id}' 2>/dev/null
```

Any team member whose `tmuxPaneId` is not in `tmux list-panes` output
(or tmux isn't running at all) is a ghost.

## Cleanup for the current incident

Team `the-cube-3621707` has two ghost supervisor members. No live
processes back them. The operator can clear them with:

```bash
jq '.members |= map(select(.agentType != "supervisor"))' \
   ~/.claude/teams/the-cube-3621707/config.json \
   > /tmp/team-config.json \
 && mv /tmp/team-config.json ~/.claude/teams/the-cube-3621707/config.json
```

The team-lead entry stays untouched. Director (this session) remains
registered in ATC and continues to own the three merge-pending
branches.

## Out of scope

- Rewriting `director-v2.md` — already documents the correct pattern;
  Layer 1 hook references it.
- Unifying v1/v2 docs — `CLAUDE.md` is still v1 and needs a separate
  cleanup pass; that's a larger effort.
- Preventing the *Supervisor* from spawning Workers via
  `Agent(team_name=...)` — same class of bug, mirror the Layer 1 hook
  pattern for worker spawns once Supervisor enforcement is proven.
