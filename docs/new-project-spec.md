# New AIRL Project Bootstrap Spec

Every new project in the AIRL ecosystem must include the following before being pushed
to GitHub or dispatched to workers.

## Required Files

### `VERSION`
Start at `0.1.0`. Semantic versioning, 0.x.y track until explicitly promoted.
Format: plain text, single line, no `v` prefix.

### `README.md`
Required sections in order:
1. **Title + one-line description**
2. **Version badge** — `**Version:** 0.1.0`
3. **What it is** — problem it solves, 2-4 sentences
4. **Build** — exact copy-pasteable commands using `$AIRL_DIR` (not `~/repos/AIRL`)
5. **Usage** — minimal working example with code snippet
6. **API reference** — table format for library repos (function | signature | description)
7. **Ecosystem** — "Depends on: X, Y. Used by: Z." or "Standalone."
8. (Optional) **Architecture** — for complex projects only

**Prohibited:** `~/repos/`, `/home/jbarnes/`, `/mnt/...` absolute paths, "Future Work"
sections, "Coming soon", "TODO" sections, marketing language.

### `CLAUDE.md`
Required sections:
1. **One-line project description**
2. **Build commands** — exact commands, including test runner
3. **Architecture** — module/file map with one-line descriptions
4. **Conventions** — naming, file layout, coding patterns
5. **Known constraints** — g3 quirks, platform limits, gotchas
6. **Source files** — table of all .airl (or .c/.rs) files with purpose

Use `$AIRL_DIR` for AIRL directory references. CLAUDE.md is read by AI agents — be
precise and complete.

### `CHANGELOG.md`
Start with:
```markdown
# Changelog

## [0.1.0] — YYYY-MM-DD
### Added
- Initial release
```

### `LICENSE`
Copy from any existing ecosystem repo (PolyForm Noncommercial 1.0.0).
Copyright line: `Copyright (c) 2026 AIRL Contributors`

### `.gitignore`
Minimum entries:
```
.worktrees/
a.out
*.o
build/
```
Add language-specific entries as needed (compiled binaries, generated files, `stdlib` symlinks).

### `tests/`
- At least one test file per major module
- Each test file must have `(defn main ...)` entry point
- Use `stdlib/test.airl` assertion functions: `assert-eq`, `assert-ne`, `assert-ok`, `assert-err`, `assert-contains`
- Output: JSON lines `{"test": "...", "status": "pass/fail"}`

### `run-tests.sh`
```bash
#!/usr/bin/env bash
set -euo pipefail
AIRL_DIR="${AIRL_DIR:-$HOME/repos/AIRL}"
G3="${G3:-$AIRL_DIR/g3}"
PASS=0; FAIL=0
for f in tests/*.airl; do
  out=$("$G3" -- "$AIRL_DIR/stdlib/test.airl" "$f" -o /tmp/test-run && /tmp/test-run)
  echo "$out"
  PASS=$((PASS + $(echo "$out" | grep -c '"pass"' || true)))
  FAIL=$((FAIL + $(echo "$out" | grep -c '"fail"' || true)))
done
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
```

## Required GitHub Setup

### `.github/workflows/ci.yml`
Minimum: build + test on every push and PR.

```yaml
name: CI
on: [push, pull_request]
jobs:
  build-and-test:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v5
      - name: Checkout AIRL
        uses: actions/checkout@v5
        with:
          repository: ${{ github.repository_owner }}/AIRL
          path: AIRL
          ref: main
      - uses: dtolnay/rust-toolchain@stable
      - name: Install dependencies
        run: sudo apt-get update && sudo apt-get install -y libz3-dev libcurl4-openssl-dev libssl-dev
      - name: Build host binary
        run: cargo build --release --features aot
        working-directory: AIRL
      - name: Compile g3
        run: bash scripts/build-g3.sh
        working-directory: AIRL
        env:
          AIRL_STDLIB: ${{ github.workspace }}/AIRL/stdlib
      - name: Run tests
        run: bash run-tests.sh
        env:
          AIRL_DIR: ${{ github.workspace }}/AIRL
          G3: ${{ github.workspace }}/AIRL/g3
```

## Required Ecosystem Registration

Before first push, update these files:

1. **`~/repos/AIRL/ECOSYSTEM.md`** — add to project table and capability map
2. **`~/repos/AIRL/ECOSYSTEM.md`** — already updated in step 1; this is the canonical registry
3. **`~/repos/airl-workflow/CLAUDE.md`** — no project list here; ECOSYSTEM.md is authoritative

## Versioning Rules

- Start at `0.1.0`
- `patch` — bug fixes, doc updates, minor corrections
- `minor` — new features, new API surface, non-breaking changes
- `major` — breaking API changes (requires explicit user approval before bumping)
- Never go to `1.0.0` without explicit user confirmation
- VERSION file and any Cargo.toml/package manifest must stay in sync

## Docs Structure (for non-trivial projects)

```
docs/
  architecture.md     — system design, data flow, key decisions
  api.md              — full API reference (hand-written until g3 doc exists)
  guides/             — task-oriented how-to docs (one file per guide)
```

## Naming Conventions

- Repo names: PascalCase for frameworks/SDKs (CairLI, AirTraffic), lowercase for tools/CLIs (airshell, airtools)
- Aviation-themed names (existing: airline, AirLock, AirTraffic, AIRLchart, airshell, AIRLOS)
- GitHub org: `minimumbuilds`
- All repos: private by default

## Checklist for Supervisors

Before submitting a new-project issue as complete:

- [ ] `VERSION` file exists, starts at `0.1.0`
- [ ] `README.md` has all required sections, no local paths
- [ ] `CLAUDE.md` has all required sections
- [ ] `CHANGELOG.md` exists with initial entry
- [ ] `LICENSE` copied from ecosystem
- [ ] `.gitignore` covers build artifacts and `.worktrees/`
- [ ] `tests/` has at least one test file with `(defn main ...)`
- [ ] `run-tests.sh` exists and passes
- [ ] `.github/workflows/ci.yml` exists
- [ ] Registered in ECOSYSTEM.md (canonical registry)
- [ ] GitHub repo created under `minimumbuilds`, pushed
- [ ] No `~/repos/`, `/home/`, `/mnt/` paths in any committed file
