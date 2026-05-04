# `airl.mod` — Per-Project AIRL Version Manifest

## Purpose

Every AIRL-consuming project declares which AIRL language version and which AIRL-library dependency versions it targets. This is the analogue of Go's `go.mod`: a single, parser-independent file at the project root that:

- pins the **minimum AIRL language version** the project requires (`airl 0.22`),
- optionally pins an **exact toolchain version** (`toolchain airl0.22.0`), and
- lists **direct AIRL-library dependencies** with their pinned versions (`require ( ... )`).

It does not replace the existing `VERSION` file (which declares the project's own version). It is purely about the project's relationship to AIRL and to other AIRL projects.

## Why not just hardcode versions in the Makefile?

Today every consumer hardcodes `AIRL_DIR ?= $(HOME)/repos/AIRL` and pulls dependencies in via Makefile source-file paths. This pins to whatever the local AIRL HEAD happens to be, with no recorded compatibility range, no validation, and no ecosystem-wide visibility into version skew. `airl.mod` makes the implicit explicit so:

- a build fails fast and clearly when the installed AIRL is too old;
- CI logs and dashboards can show which projects target which AIRL version;
- a future spec can have the AIRL compiler itself enforce `airl.mod` at compile time (Phase 2 — see plan).

## File Format

Line-based, parser-independent. One directive per line. Blank lines and `#`-prefixed lines are ignored. The grammar is intentionally trivial so it can be parsed by shell scripts, Makefiles, CI tools, and (eventually) the AIRL compiler without a dependency on AIRL itself.

```
airl <major.minor>
toolchain airl<major.minor.patch>

require (
    <dep-name> <version>
    <dep-name> <version>
)
```

### Directives

#### `airl <major.minor>`

**Required.** The minimum AIRL language version the project supports. The validator fails the build if the installed AIRL's `VERSION` file is below this floor, using semver minor-level comparison.

```
airl 0.22
```

There is intentionally no patch component — the language version is a *capability floor*, not an exact identity. A project that declares `airl 0.22` builds fine against `0.22.0`, `0.22.5`, or `0.23.1`.

#### `toolchain airl<major.minor.patch>`

**Optional.** An exact compiler version pin. If present, the validator additionally fails the build when the installed AIRL's `VERSION` doesn't match exactly. Use this only when the project depends on a compiler-version-specific behavior (e.g. a bug fix landed in 0.22.3) — most projects should omit it.

```
toolchain airl0.22.0
```

The `airl` prefix is part of the syntax (mirrors Go's `toolchain go1.22.3`). It exists so toolchain pins are visually distinct from the language floor.

#### `require ( ... )`

**Optional.** Direct AIRL-library dependencies. Each line inside the block is `<dep-name> <version>` where `<dep-name>` is the directory name of the dependency repo under `~/repos/` (or whatever `AIRL_REPOS_ROOT` resolves to) and `<version>` is the expected contents of that dep's `VERSION` file.

```
require (
    AIRL_castle 0.4.5
    AirSeal     0.3.1
)
```

The validator reads `$AIRL_REPOS_ROOT/<dep-name>/VERSION` and fails if the contents don't match the declared version. This catches the case where a project assumes `AIRL_castle 0.4.5` is checked out locally but the user has bumped it to `0.5.0` without re-validating.

Transitive dependencies are not tracked in Phase 1. Only direct deps belong here.

## What's NOT in `airl.mod`

- **No `module` line.** Go's `module` directive declares a package import path; AIRL has no import-path system, so the directory name is the project identity. Adding it would be ceremony with no information.
- **No VCS / git provenance.** Compiled-binary build info (Phase 2) will not embed git commits.
- **No transitive dependency lockfile.** Phase 1 records direct deps only. A `go.sum`-style lockfile is deferred.
- **No build constraints, feature flags, or per-file directives.** Those land in Phase 2 inside the compiler.

## Example

A typical `airl.mod` for a project depending on two AIRL libraries, with no toolchain pin:

```
airl 0.22

require (
    AIRL_castle 0.4.5
    AirSeal     0.3.1
)
```

A project that needs an exact compiler version because of a bug-fix dependency:

```
airl 0.22
toolchain airl0.22.3

require (
    AIRL_castle 0.4.5
)
```

A project with no AIRL-library deps (only stdlib):

```
airl 0.22
```

## Validator

`airl-workflow/scripts/airl-mod-verify.sh` reads `airl.mod` from the current directory (or a path passed as `$1`), reads `$AIRL_DIR/VERSION` (default `~/repos/AIRL`), and exits non-zero with a clear error if any constraint is violated. See the script's own header for invocation details.

Each AIRL-consuming project's `Makefile` should wire it into the build:

```make
AIRL_WORKFLOW ?= $(HOME)/repos/airl-workflow

verify-versions: airl.mod
	@bash $(AIRL_WORKFLOW)/scripts/airl-mod-verify.sh

build: verify-versions
	$(G3) ...
```

## Rollout Status

Phase 1 of the `airl.mod` plan: schema + validator + per-repo adoption across all AIRL-consuming projects. Phase 2 (AIRL-side enforcement, embedded build info, runtime version probe, build constraints, toolchain installer, g3 version linkage) is operator-spec'd separately.

See `/home/jbarnes/.claude/plans/proud-knitting-duckling.md` for the full plan.
