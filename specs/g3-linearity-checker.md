# Spec: g3 Linearity Checker (Ownership/Move Tracking)

**Date:** 2026-04-15
**Repo:** AIRL
**Priority:** Medium (compiler correctness — last major parity gap)
**Status:** Ready for implementation
**Depends on:** None

---

## Context

The Rust compiler has a 700-line linearity checking pass (`crates/airl-types/src/linearity.rs`) that tracks ownership of values through the AST. It catches use-after-move, double-move, borrow-while-moved, and branch disagreement errors at compile time.

g3 has **zero** linearity checking. It relies on runtime refcounting in the generated C code for memory safety. This means ownership violations that the Rust compiler catches at compile time only surface at runtime in g3-compiled code — or worse, go undetected on untested code paths.

### Rust Compiler Reference

**Entry point:** `LinearityChecker::check_fn(def: &FnDef)` (linearity.rs:202)

**State machine per binding:**
```
Owned → Moved { moved_at: Span }     (via track_move)
Owned → Borrowed { kind, count }      (via track_borrow)
Borrowed → Owned                      (via scope exit / restore)
Moved is terminal                     (any access is an error)
```

**Pipeline position:** After type checking, before Z3 verification (pipeline.rs:351-388).

**Error handling modes:**
- `check` mode: linearity errors are FATAL (hard compile error)
- `run` mode with `AIRL_STRICT`: FATAL
- `run` mode without strict: WARNINGS only (runtime enforcement via MarkMoved/CheckNotMoved opcodes)

**Copy types** (non-linear, can be used multiple times): all numeric primitives (`I64`, `F64`, `Bool`, `Nat`, `()`). Everything else is linear: `String`, `List`, `Dict`, `Func`, user-defined types.

## Design

### Part A: Data Structures

Create `bootstrap/linearity.airl` (~500-700 lines).

**Ownership state** — represented as tagged values in a binding map (list of `(name state)` pairs):
- `"owned"` — can be moved or borrowed
- `"moved"` — consumed; any further access is an error  
- `"borrowed"` — currently lent out; cannot be moved until borrow ends
- `"copy"` — copy-type binding; never consumed

**Binding map** — a list of `(name state)` pairs, using the same functional cons-list approach as `param-map` in the Z3 bridge. Lookup walks the list; first match wins (shadowing handled naturally by prepending).

**Snapshot** — since AIRL lists are immutable values, snapshotting is free — just save the current binding-map reference. Restore by rebinding to the saved value.

### Part B: Core Functions

```airl
;; Entry point — check all defns in a module
(defn linearity-check-module
  :sig [(tops : List) (mode : String) -> List]
  ;; mode: "check" (fatal) | "warn" (warnings only)
  ;; Returns: list of diagnostic strings (empty = no errors)
  ...)

;; Check one function definition
(defn linearity-check-fn
  :sig [(defn-ast : _) (mode : String) -> List]
  ;; 1. Build initial binding-map from params (all "owned" unless copy-type)
  ;; 2. Walk the body expression
  ;; 3. Return diagnostics
  ...)

;; Walk an expression, updating binding-map, returning (updated-map diagnostics)
(defn linearity-check-expr
  :sig [(expr : _) (bindings : List) -> List]  ;; returns (bindings diagnostics)
  ...)
```

### Part C: Expression Handlers

**Symbol reference** (`ASTSymbol name`):
- Look up `name` in binding-map
- If state is `"moved"` → emit `"use of moved value 'name'"` 
- If state is `"owned"` → this is a read; in a move context, transition to `"moved"`
- If state is `"copy"` → no-op (always safe)
- If not found → emit `"use of undefined value 'name'"` (or skip — may be a global/builtin)

**Let binding** (`ASTLet name init body`):
- Check `init` expression (may move values used in it)
- Add `(name "owned")` to binding-map (or `"copy"` if init type is copy-type)
- Check `body` with updated map
- Remove `name` binding on exit (scope ends)

**Do block** (`ASTDo exprs`):
- Check each expression sequentially, threading binding-map through

**If/else** (`ASTIf cond then else`):
- Check `cond`, get updated map
- **Snapshot** the binding-map
- Check `then` branch → get `then-map`
- **Restore** to snapshot
- Check `else` branch → get `else-map`
- **Merge** `then-map` and `else-map`: for each binding, if one branch moved it and the other didn't → emit `"branches disagree on ownership of 'name': moved in one branch but not the other"`
- Result map: if both agree "moved" → "moved"; if both agree "owned" → "owned"

**Match** (`ASTMatch scrutinee arms`):
- Check `scrutinee`
- Snapshot binding-map
- For each arm: restore to snapshot, introduce pattern bindings, check arm body, collect result map
- Merge all arm result maps pairwise (same rule as if/else)

**Function call** (`ASTCall callee args`):
- For each argument that is a simple symbol reference:
  - Look up callee's parameter ownership annotation (if known)
  - `Own` (default): `track_move` on the argument binding
  - `Ref`: no state change (immutable borrow — simplified for g3 v1)
  - `Copy`: no state change
- For complex argument expressions: recurse into them

**Lambda** (`ASTLambda params body`):
- Push new scope with params as "owned"
- Check body
- Pop scope
- No capture analysis in v1 (matches Rust compiler's current behavior — linearity.rs:312-317 notes no capture analysis yet)

### Part D: Copy-Type Detection

```airl
(defn is-copy-type
  :sig [(type-name : String) -> Bool]
  :body
    (if (= type-name "Int") true
    (if (= type-name "I64") true
    (if (= type-name "F64") true
    (if (= type-name "Float") true
    (if (= type-name "Bool") true
    (if (= type-name "Nat") true
      false)))))))
```

Everything not in this list is linear: `String`, `List`, `Dict`, `Func`, user-defined types.

### Part E: Branch Merge Algorithm

```airl
(defn merge-branch-states
  :sig [(map-a : List) (map-b : List) (base : List) -> List]
  ;; For each binding in base:
  ;;   state-a = lookup in map-a
  ;;   state-b = lookup in map-b
  ;;   if state-a = "moved" AND state-b = "owned" → diagnostic
  ;;   if state-a = "owned" AND state-b = "moved" → diagnostic
  ;;   if both "moved" → "moved" in result
  ;;   if both "owned" → "owned" in result
  ;; Returns: (merged-map diagnostics)
  ...)
```

### Part F: Integration into g3 Pipeline

In `bootstrap/g3_compiler.airl`, add linearity checking after type checking and before Z3 verification:

```airl
;; After typecheck, before z3-verify:
(let (lin-diags : List (linearity-check-module tops mode))
  (if (empty? lin-diags)
    ;; Clean — proceed to Z3
    (g3-compile-source-with-z3 ...)
    ;; Errors found
    (if (= mode "check")
      (do (for-each lin-diags (fn [d] (eprintln d)))
          (exit 1))
      ;; Warn mode — print warnings, continue
      (do (for-each lin-diags (fn [d] (eprintln (str "warning: " d))))
          (g3-compile-source-with-z3 ...)))))
```

### Part G: Strict Mode Integration

When `AIRL_STRICT_VERIFY=1` is set (already read in g3_compiler.airl for Z3 strict mode), linearity errors should also be FATAL regardless of mode. This matches the Rust compiler's behavior where `AIRL_STRICT` makes linearity errors fatal in run mode.

## Files

- `bootstrap/linearity.airl` — **NEW** — the full linearity checker (~500-700 lines)
- `bootstrap/g3_compiler.airl` — integrate linearity checking into compilation pipeline
- `scripts/build-g3.sh` — add `linearity.airl` to the g3 source file list (before `g3_compiler.airl`, after `typecheck.airl`)

No Rust-side changes needed — this is a pure g3/AIRL-side feature.

## Testing

- AIRL test: use-after-move — `(let (x (list 1 2)) (consume x) x)` → error: "use of moved value 'x'"
- AIRL test: double-move — `(let (x (list 1 2)) (f x) (g x))` → error on second use
- AIRL test: copy-type ok — `(let (x 42) (+ x x))` → no error (Int is copy)
- AIRL test: string is linear — `(let (s "hello") (f s) (g s))` → error (String is not copy)
- AIRL test: branch disagreement — `(if cond (consume x) x)` → error: "branches disagree on ownership"
- AIRL test: branch agreement — `(if cond (consume x) (consume x))` → ok (both move)
- AIRL test: match arms must agree — same rule applied to match
- AIRL test: let scope — `(let (x (list 1)) (let (y x) y))` → ok (x moved to y, y returned)
- AIRL test: lambda — `(let (f (fn [x] x)) (f (list 1)))` → ok
- AIRL test: warn mode — same errors but printed as warnings, compilation continues
- AIRL test: strict mode — `AIRL_STRICT_VERIFY=1` makes linearity errors fatal in all modes
- Fixpoint: **RISK** — g3's own source code may have linearity violations that were previously uncaught. The checker must either:
  - Run in warn mode during self-compilation (recommended for v1)
  - Or have all violations in g3's own code fixed first
  Recommend: g3 self-compile runs linearity in warn mode. User code defaults to check mode.

## Bump

Minor — this is a new compiler feature (static analysis pass), not a patch. Users may see new compile errors on previously-accepted code.
