# Spec: Rewrite README — Lead with Token Efficiency, Ecosystem as Proof

**Date:** 2026-04-14
**Repo:** AIRL
**Priority:** Critical
**Source:** AIRL-review-readme-rewrite-spec.md
**Status:** Ready for implementation

---

## Context

The README leads with token efficiency but undermines itself with a fabricated performance table. The actual strongest evidence — a full software ecosystem built in 3 weeks — is buried as a bare project list at the bottom. The connection between token efficiency and that outcome is never made.

## Design

### 1. Restructure the narrative order

Current: token efficiency → "Why Not Python" → features → build → performance table (fabricated) → architecture → ecosystem (bare list)

Proposed:
1. **What AIRL is** — keep existing one-paragraph thesis
2. **Token efficiency as core value proposition** — economic and engineering argument (fewer tokens = lower cost, faster generation, less hallucination surface). Keep 0.43x claim. Connect to development velocity.
3. **The ecosystem as proof** — "22 projects, ~168K LOC, built in 3 weeks." Evidence that token efficiency translates to real output. Highlight range: kernel to Kafka SDK to SSH client.
4. **Why it works** — S-expression syntax (zero ambiguity), mandatory contracts (structural correctness), linear ownership (memory safety without GC)
5. **Correctness** — 100% on 100 benchmark tasks. Connect to contracts.
6. **How it works** — architecture, compiler pipeline, self-hosting, Z3
7. **Build instructions**
8. **Performance** — honest section replacing fabricated table

### 2. Fix specific claims

| Current claim | Action |
|---------------|--------|
| "42x faster than Python" (performance table) | **Remove.** Fabricated from disabled optimization. |
| "42× faster than Python" (Project Stats) | **Remove.** |
| "0.43× completion tokens vs Python" | **Keep and elevate.** Ensure consistent with ECOSYSTEM.md. |
| Version "v0.11.1" | **Update** to match VERSION file. |

### 3. Elevate the ecosystem table

Replace bare 12-line project list with categorized summary showing breadth, scale, and timeline. Group by: Infrastructure, Networking & Protocols, Web, Tooling, UI & Terminal, AI & Integration. Include LOC and commit counts. Name the 3-week timeline explicitly.

### 4. Replace performance section

Remove fabricated table. Replace with honest context citing the Kafka benchmark (75% of librdkafka sync throughput), naming boxing as the bottleneck, and setting expectations for unboxed AOT.

### 5. Connect the dots

Make the causal chain explicit near the top: token efficiency → correctness → development velocity → ecosystem as proof.

## Dependencies

- SPEC-002 (version fix) — subsumed by this rewrite
- SPEC-001 (performance table removal) — subsumed by this rewrite
- SPEC-012 (ECOSYSTEM.md cleanup) — should use same token efficiency number

## Testing

- Verify no fabricated performance claims remain (grep for "42x", "42×")
- Verify version matches VERSION file
- Verify token efficiency number is consistent across README and ECOSYSTEM.md
- Visual review of narrative flow
