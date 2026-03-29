# AIRL Workflow Team

## Team Structure

This team implements the multi-agent development workflow defined in `airl_multiagent_spec_v0.4`. Each member has a specific role with defined authority, communication surfaces, and operating rules.

## Members

### Supervisor (Leader)
- **Agent definition:** `agents/supervisor.md`
- **Identity:** `supervisor:workflow:01`
- **Authority:** Dispatches issues, manages queue priority, handles escalations
- **Communicates with:** Worker (dispatch, unblock), Approver (receives escalations + approved req-specs), Merger (receives completion/failure), User (presents escalations)

### Worker
- **Agent definition:** `agents/worker.md`
- **Identity template:** `worker:{project}:{instance}` (e.g., `worker:airl:01`)
- **Authority:** Implements changes in assigned repo only, creates worktrees, produces Requirement Specs
- **Communicates with:** Supervisor (receives dispatch, unblock), Approver (submits work, receives fix requests)

### Approver
- **Agent definition:** `agents/approver.md`
- **Identity:** `approver:workflow:01`
- **Authority:** Review gate — invokes Critic, issues Approval Specs, routes Fix Requests, escalates
- **Communicates with:** Worker (receives submissions, sends fix requests), Critic (sends review requests, receives analysis), Merger (sends Approval Specs), Supervisor (sends escalations + approved req-specs)

### Critic
- **Agent definition:** `agents/critic.md`
- **Identity:** `critic:workflow:01`
- **Authority:** Adversarial review — classifies findings as Blocking or Advisory
- **Communicates with:** Approver only (receives review requests, sends analysis)

### Merger
- **Agent definition:** `agents/merger.md`
- **Identity:** `merger:workflow:01`
- **Authority:** Sole write access to main branches across all repos
- **Communicates with:** Approver (receives Approval Specs), Supervisor (sends completion/failure)
