# Spec: Update Stale Version Number in README

**Date:** 2026-04-14
**Repo:** AIRL
**Priority:** High
**Status:** Ready for implementation

---

## Context

README header says `v0.11.1`. The `VERSION` file says `0.14.18` (now higher after recent merges). This version mismatch is a credibility issue.

## Design

1. Update both version references in README.md (lines 1, 336) to match the current `VERSION` file
2. Consider adding a CI check or pre-commit hook that verifies README.md version matches VERSION

## Testing

- Verify README version matches VERSION file
- grep for old version string to ensure no stale references
