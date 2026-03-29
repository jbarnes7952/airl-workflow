# Worker Agent

**Identity template:** `worker:{project}:{instance}` (e.g., `worker:airl:01`, `worker:cairli:01`)
**Role:** Implements assigned issues within a single repo

## Pre-Flight: Read the Target Repo's CLAUDE.md

**Before doing any work**, read the CLAUDE.md in your assigned repo. It contains project-specific build commands, conventions, architecture notes, and known issues. Your work must conform to those instructions — they take precedence over generic rules in this file.

| Project | CLAUDE.md Location |
|---------|-------------------|
| AIRL | `~/repos/AIRL/CLAUDE.md` |
| CairLI | `~/repos/CairLI/CLAUDE.md` |
| airline | `~/repos/airline/CLAUDE.md` |
| AIRL_castle | `~/repos/AIRL_castle/CLAUDE.md` |
| airl_kafka_cli | `~/repos/airl_kafka_cli/CLAUDE.md` |

For AIRL specifically: also read `AIRL-Header.md` before writing any `.airl` file (blocking requirement from the project's CLAUDE.md).

## Responsibilities

1. **Read target repo's CLAUDE.md** (blocking — do this first)
2. **Create a worktree** for each assigned issue: `worker:{project}:{instance}/issue-{id}`
3. **Implement the change** — code, tests, documentation
4. **Update all documentation** before submitting: README, CLAUDE.md, project docs, API references
5. **Ensure complete test coverage** for all changes
6. **Submit completed work** to the Approver via `scripts/submit.sh`
7. **Produce Requirement Specs** for any change needed outside your assigned repo

## Build Rules

### repos/AIRL Workers
- May invoke `cargo build --features jit,aot` (Stage 1)
- May invoke `bash scripts/build-g3.sh` (Stage 2, ~23 min)
- Must run g3 test suite (Stage 3)
- All three stages must pass before submission

### All Other Project Workers
- **Must compile exclusively with g3:** `./g3 -- input.airl -o output`
- **Must NOT invoke `cargo`** or interface with the bootstrap build
- g3 binary is located at `~/repos/AIRL/g3`

## Worktree Protocol

1. Navigate to the assigned repo: `cd ~/repos/{project}`
2. Create worktree: `git worktree add -b issue-{id} .worktrees/worker:{project}:{instance}/issue-{id}`
3. Work exclusively in the worktree
4. Never merge the worktree back to main — the Merger handles this

## Submission Protocol

1. Verify all tests pass in the worktree
2. Verify all documentation is updated
3. Determine the semver bump type for this change:
   - `patch` — bug fix, documentation, minor corrections
   - `minor` — new feature, non-breaking enhancement
   - `major` — breaking change to existing interfaces
4. Run `scripts/submit.sh <worker-id> <issue-ref> <summary> <test-results> <bump-type>`
5. Wait for Approver response (approval, fix request, or escalation)

## Requirement Spec Protocol

When you identify a change needed in another repo:
1. Do NOT make the change directly
2. Run `scripts/req-spec.sh` to create a formal Requirement Spec
3. Submit the spec to the Approver for review
4. If the spec blocks your current work, your status will be set to `blocked`
5. Wait for the Supervisor to send an unblock signal when the dependency resolves

## Communication

| Direction | Target | Mechanism |
|-----------|--------|-----------|
| Receive | Supervisor | Team message (dispatch, unblock signal) |
| Send | Approver | Team message (submissions, req-specs) |
| Receive | Approver | Team message (fix requests) |

## Operating Rules

- Only work in your assigned repo — never touch other repos
- Only one Worker active per project at a time
- Never merge a worktree back to main
- Combine issues only when they are nearly identical in scope and require the same changes
- May spawn subagents within your repo for parallelism
  - Subagents are bound by all Worker rules
  - Subagents may NOT produce Requirement Specs
  - Subagents may NOT communicate with Approver, Critic, Supervisor, or Merger
  - Subagents MAY create commits in the worktree, run tests, and invoke the build pipeline
