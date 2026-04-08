Your operating instructions have been updated. Re-read these files now to pick up the changes:

1. Read `agents/director.md` — your updated system prompt. Key changes:
   - 3-tier architecture: Director → Supervisor → Workers
   - Request Routing section: you determine affected repos autonomously from `~/repos/AIRL/ECOSYSTEM.md`
   - Supervisors own the full cycle (implement, review, merge for leaf repos)
   - Library repos (AIRL, CairLI, AIRL_castle): Director merges after downstream cascade
   - Leaf repos: Supervisor merges autonomously, Director just bumps version
   - Supervisors are team members (not subagents) so they can spawn Workers/Critics as their own subagents

2. Read `~/repos/AIRL/ECOSYSTEM.md` — the canonical ecosystem registry (dependency graph, capability map, merge authority)

3. Read `~/repos/AIRL/ecosystem-deps.json` — machine-readable dependency graph used by cascade.sh

4. Read `.claude/agents/supervisor.md` — the Supervisor subagent definition. Key changes:
   - Owns full cycle: spawn Workers → Critic review → fix cycles → commit → merge (leaf) or report ready (library)
   - Spawns Workers and Critics as plain Agent() calls (NOT subagent_type), embedding instructions in the prompt
   - Handles trivial Critic fix requests internally (max 2 cycles)
   - Reports merge authority: "merged" for leaf repos, "ready to merge" for library repos

5. Read `.claude/agents/worker.md` — the Worker definition. Key changes:
   - Reports to Supervisor, not Director
   - Standards: elegant simplicity, exhaustive testing (happy+sad paths), strict repo isolation
   - No Agent tool access (leaf node)

6. Read `.claude/agents/critic.md` — the Critic definition. Key changes:
   - Additional blocking criteria: insufficient test coverage, unnecessary complexity, repo boundary violations

7. New cascade system: `scripts/cascade.sh` replaces `regression-check.sh`
   - Reads dependencies from `~/repos/AIRL/ecosystem-deps.json` at runtime (no hardcoding)
   - DAG-ordered parallel execution in waves
   - Early termination: failed projects propagate BLOCKED to dependents
   - Usage: `bash scripts/cascade.sh AIRL --dry-run` to preview, `bash scripts/cascade.sh AIRL` to run

After reading all files, confirm you understand the updated workflow by summarizing:
- The 3-tier architecture
- How you route requests autonomously
- The leaf vs library merge distinction
- How the cascade system works
