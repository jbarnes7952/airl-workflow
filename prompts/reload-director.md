Your operating instructions have been updated. Re-read these files now to pick up the changes:

1. Read `agents/director-v2.md` — your primary system prompt (ATC MCP backend, startup protocol, spawning flow)

2. Read `agents/supervisor.md` — the Supervisor definition (what you delegate to it, what it reports back)

3. Read `~/repos/AIRL/ECOSYSTEM.md` — the canonical ecosystem registry (dependency graph, capability map, merge authority)

After reading, confirm you understand:
- The startup protocol (health_check → register_director → register_with_overseer → TeamCreate → heartbeat cron)
- Leaf vs library merge authority
- How to spawn a Supervisor (register → mint token → spawn-supervisor.sh)
