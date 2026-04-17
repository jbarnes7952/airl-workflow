# Research Output: {requirement-summary}

**Research ID:** {RESEARCH_ID}
**Researcher:** {researcher-identity}
**Requirement Source:** {spec-file-path | "(inline)"}
**Outcome:** {PLANS | NEW_REPO | REJECT}
**Researched at:** {datetime}

---

## Affected Repos

<!-- One section per repo. Order them by dependency (upstream first). -->

### {repo-name}

- **What:** {what needs to change at a high level}
- **Why:** {why this repo is affected — which capability, API, or interface}
- **Order:** {1 | 2 | 3 — sequence relative to other affected repos}
- **Depends on:** {other repo changes that must land first, or "none"}
- **Scope:** {trivial | small | medium | large}
- **Implementation notes:** {key design decisions, specific files/functions to touch, constraints}

<!-- Repeat for each affected repo -->

---

## New Repo Required

<!-- Include ONLY if outcome is NEW_REPO. Delete section if not applicable. -->

- **Proposed name:** {repo-name — follow aviation-themed ecosystem conventions}
- **Purpose:** {one-line functional description of what the repo does}
- **Language:** {AIRL | Rust | C | C+asm}
- **Depends on:** {existing repos this will import/consume, or "none"}
- **Rationale:** {why no existing repo covers this requirement — what gap it fills}

---

## Rejection Reason

<!-- Include ONLY if outcome is REJECT. Delete section if not applicable. -->

**Why this cannot be satisfied:**

{Detailed explanation: what was requested, what specific technical or design constraint makes it infeasible, and what would need to change for it to become feasible in the future.}

---

## Notes

{Risks, alternative approaches considered and why they were ruled out, caveats, or anything the Director should know before proceeding to dispatch.}
