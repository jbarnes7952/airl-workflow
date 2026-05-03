# AIRL Workflow Agents

## Hierarchy

```
Overseer (optional, one per operator)
  |
User
  |
Director (single Claude Code session)
  |
  |-- Supervisor:<project> (detached subprocess)
  |     |-- Worker (plain subagent, one per issue)
  |     '-- Critic (plain subagent, spawned after Workers complete)
  |
  '-- ...up to 5 Supervisors in parallel
```

## Roles

### Overseer
- **Agent definition:** `agents/overseer.md`
- **Identity:** `overseer:${AIRL_USER}:01`
- **Authority:** Consolidates cross-Director escalations, monitors the agent fleet, broadcasts pause/resume/shutdown signals. Does not dispatch issues, spawn agents, or interact with Gitea.
- **Communicates with:** Directors (receives escalations, sends resolutions/broadcasts), operator (surfaces items needing human attention)

### Director
- **Agent definition:** `agents/director-v2.md`
- **Identity:** `director:workflow:${AIRL_USER}:01`
- **Authority:** Spec intake, issue decomposition, dispatch to Supervisors, final approval, library-repo merges, cross-repo coordination
- **Communicates with:** Overseer (escalations up), Supervisors (dispatch, unblock, receive completions), operator (clarification, escalations in standalone mode)

### Supervisor
- **Agent definition:** `agents/supervisor.md`
- **Identity template:** `supervisor:<project>:<user>:01`
- **Authority:** Owns a single project's queue for the session. Spawns parallel Workers for independent issues, runs Critic review, handles trivial fix cycles (max 2 rounds), leaf-repo merges, reports to Director.
- **Communicates with:** Director (receives dispatch, sends completion/escalation), Workers (spawn, receive results), Critic (spawn, receive review)

### Worker
- **Agent definition:** `.claude/agents/worker.md` (spawned via `Agent(subagent_type="worker")`)
- **Identity template:** `worker:<project>:<instance>`
- **Authority:** Implements changes in assigned repo only. Creates worktree, implements, tests, reports to Supervisor.
- **Communicates with:** Supervisor only (receives dispatch, reports result)

### Critic
- **Agent definition:** `.claude/agents/critic.md` (spawned via `Agent(subagent_type="critic")`)
- **Identity:** `critic:<project>:<issue-ref>` (ephemeral — spawned per review cycle)
- **Authority:** Adversarial review — classifies findings as Blocking (with named category) or Advisory. Trivial blocks fixed internally; substantive blocks escalate to Supervisor.
- **Communicates with:** Supervisor only (receives review request, sends analysis)

### Researcher
- **Agent definition:** `.claude/agents/researcher.md` (spawned via `Agent(subagent_type="researcher")`)
- **Identity template:** `researcher:workflow:<user>:01`
- **Authority:** Read-only ecosystem analysis for ambiguous or cross-repo intake. Makes no changes, creates no worktrees.
- **Communicates with:** Director only (receives requirement, returns findings)

### Test Enforcer
- **Agent definition:** `.claude/agents/test-enforcer.md` (spawned via `Agent(subagent_type="test-enforcer")`)
- **Identity template:** `test-enforcer:<project>:<issue-ref>`
- **Authority:** Validates test coverage for a completed Worker's change. Reports pass/fail to Supervisor.
- **Communicates with:** Supervisor only (receives assignment, reports coverage verdict)

### Deployer
- **Agent definition:** `agents/deployer.md`
- **Authority:** Handles ATC infrastructure deploys via the `deploy_requests` queue on the NAS. Triggered automatically by `merge_approved` when `atc/**` files change.
- **Communicates with:** ATC MCP server only (polls deploy queue, executes rebuilds)
