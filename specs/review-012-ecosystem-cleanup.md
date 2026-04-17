# Spec: ECOSYSTEM.md Consistency Cleanup

**Date:** 2026-04-14
**Repo:** AIRL
**Priority:** Medium
**Status:** Ready for implementation

---

## Context

Multiple inconsistencies in ECOSYSTEM.md reduce credibility:
1. Two conflicting version numbers within the same file (v1.1.1 on line 12, v0.11.2 on line 443), neither matching VERSION
2. Token efficiency claimed as "2.7x" vs README's "0.43x" (2.3x) vs measured 0.38x (2.6x)
3. Five scaffold projects (0 LOC, unimplemented) listed alongside functional projects
4. LOC counts (36K Rust) don't match audit findings (~44K Rust)

## Design

1. Fix both version references to match `VERSION` file (currently 0.15.0)
2. Reconcile token efficiency number with README — use a single figure backed by measured data (0.38x from Run 014, reported as ~0.43x conservatively)
3. Move scaffold projects (AirSeal, AirPost, AirHangar, AirFlux, platy-airl) to a separate "Roadmap" or "Planned" section
4. Re-run LOC counts with a consistent tool (tokei/cloc) and document methodology
5. Consider generating the stats table automatically from actual repo data

## Related

- SPEC-002 (README version) should be done in the same pass
- SPEC-013 (README rewrite) should reference the same token efficiency number

## Testing

- Verify all version strings in ECOSYSTEM.md match VERSION file
- Verify token efficiency claim is consistent with README
- Verify scaffold projects are clearly separated from functional projects
- grep for stale version strings
