# Spec 07: Builtin Deregistration + Stdlib Migration

**Depends on:** Spec 06 (confirms extern-c I/O pattern works)
**Repos affected:** ALL AIRL ecosystem repos + AIRL core
**Bump:** AIRL major (1.0.0) — this is a breaking change to the builtin surface

## Goal

Remove ~108 Rust builtins from the compiler registry, rename `b-` prefixed AIRL stdlib functions to their canonical names, and update all ecosystem source code and documentation.

## What changes

### Phase 1: Deregister Rust builtins (AIRL core)

Remove entries from three files per builtin:
- `crates/airl-types/src/checker.rs` — type signature
- `crates/airl-runtime/src/bytecode_aot.rs` — AOT codegen import
- `crates/airl-runtime/src/bytecode_vm.rs` — VM dispatch

**Order matters.** Remove in reverse dependency order so tests catch breakage early:

| Batch | Category | Count | Risk |
|-------|----------|-------|------|
| 1 | Dead code (Spec 04 identified) | 7 | Zero — unreachable |
| 2 | Shadowed list ops (AIRL stdlib wins) | 8 | Low — verify stdlib versions work |
| 3 | Map wrappers (map-values, map-size, map-from, map-get-or) | 4 | Low — write AIRL wrappers first |
| 4 | String ops (replaced by b-string stdlib) | 10 | Medium — rename b- functions |
| 5 | JSON + Base64 (replaced by b-json/b-base64 stdlib) | 6 | Medium — rename b- functions |
| 6 | Crypto (replaced by b-sha256/b-hmac/b-pbkdf2 stdlib) | 6 | Medium — rename b- functions |
| 7 | I/O wrappers (replaced by extern-c + AIRL wrappers) | ~50 | High — most ecosystem impact |
| 8 | Path ops (replaced by pure AIRL) | 5 | Low — pure string manipulation |

**After each batch:** rebuild g3, run AOT tests, rebuild one ecosystem project (AIRL_castle is the best canary — it uses strings, JSON, crypto, TCP).

### Phase 2: Rename b- functions (AIRL stdlib)

For each stdlib file, rename `b-` prefix to canonical name:

| File | Rename |
|------|--------|
| `stdlib/string.airl` | `b-starts-with` → `starts-with`, `b-ends-with` → `ends-with`, etc. (10 functions) |
| `stdlib/json.airl` | `b-json-parse` → `json-parse`, `b-json-stringify` → `json-stringify` |
| `stdlib/base64.airl` | `b-base64-encode` → `base64-encode`, `b-base64-decode` → `base64-decode` |
| `stdlib/sha256.airl` | `b-sha256` → `sha256`, `b-sha256-bytes` → `sha256-bytes` |
| `stdlib/hmac.airl` | `b-hmac-sha256` → `hmac-sha256`, etc. |
| `stdlib/pbkdf2.airl` | `b-pbkdf2-sha256` → `pbkdf2-sha256`, etc. |

This MUST happen AFTER the corresponding Rust builtins are deregistered (Phase 1), otherwise the builtin shadows the stdlib function.

### Phase 3: Update ecosystem source code

Every project that calls a removed builtin needs updating. Most calls stay the same (the function name doesn't change — `starts-with` was a builtin, now it's a stdlib function). But any project using the `b-` prefixed functions (if adopted early) needs updating.

Projects to verify (rebuild + test each):

| Project | Uses | Risk |
|---------|------|------|
| AIRL_castle | strings, JSON, crypto, TCP | High — heaviest builtin user |
| AirTraffic | JSON, strings | Medium |
| CairLI | strings | Low |
| airl_kafka_cli | strings, CairLI | Low |
| airline | strings | Low |
| AIReqL | strings, TCP | Medium |
| airlhttp | strings, TCP | Medium |
| airtools | strings | Low |
| AIRLchart | strings | Low |
| airlDelivery | strings | Low |
| airshell | strings, I/O | Medium |
| mynameisAIRL | strings, JSON | Low |

### Phase 4: Update documentation

| Document | Changes |
|----------|---------|
| `AIRL-LLM-Guide.md` | Remove builtin listings for migrated functions. Add stdlib import instructions. Document `extern-c` syntax. |
| `AIRL-Header.md` | Split into "Intrinsics" (always available) and "Stdlib" (import needed) sections. Remove migrated builtins from the intrinsics list. |
| `AIRL-Language-Specification-v0.1.0.md` | Add stdlib and extern-c sections. |
| `ECOSYSTEM.md` | Update AIRL component table — `airl-rt` description changes. |
| `docs/legacy-rust-toolchain.md` | Update crate descriptions. |
| Per-project CLAUDE.md files | Remove any builtin-specific instructions that changed. |

### Phase 5: Update mynameisAIRL

The AIRL-LLM-Guide.md is served by mynameisAIRL as an MCP prompt. After updating the guide, rebuild and redeploy mynameisAIRL so LLMs get the correct builtin/stdlib information.

## Execution strategy

This is a multi-repo coordinated change. **Do NOT parallelize across batches** — each batch depends on the previous one passing tests.

Within each batch:
1. Deregister builtins in AIRL core
2. Rename `b-` functions in stdlib (if applicable)
3. Rebuild g3
4. Run AOT tests
5. Rebuild AIRL_castle as canary
6. If green: commit and move to next batch

After all batches:
7. Rebuild every ecosystem project
8. Update all docs
9. Rebuild mynameisAIRL
10. Version bump AIRL to 1.0.0

## Rollback plan

If a batch breaks something:
- The Rust builtin is still in the source (just deregistered from the map). Re-add the map entry to restore it.
- The `b-` stdlib function still exists alongside. No data loss.

## Estimated scope

| Item | Count |
|------|-------|
| Builtins to deregister | ~108 |
| Stdlib functions to rename | ~26 |
| Ecosystem projects to rebuild | 12 |
| Doc files to update | ~8 |
| Batches | 8 |

## Acceptance

- g3 compiles itself (fixpoint still works)
- All AOT tests pass
- All ecosystem projects compile and pass tests
- AIRL-LLM-Guide.md accurately reflects the new stdlib/intrinsic split
- mynameisAIRL serves the updated guide
- `cargo test` passes for all AIRL crates
- AIRL version bumped to 1.0.0
