# Spec: Fix g3 Linearity Checker False Positives + Bootstrap Warnings

**Date:** 2026-04-15
**Repo:** AIRL
**Priority:** High (correctness — false positives undermine trust in the checker)
**Status:** Ready for implementation
**Depends on:** issue-141 (linearity checker)

---

## Context

The linearity checker shipped in v0.21.0 produces 1368 warnings when g3 compiles itself. The vast majority are **false positives** caused by the checker treating every function call argument as `Own` (moved). In reality, most AIRL builtins use `Ref` or `Copy` semantics — they read their arguments without consuming them.

Examples of false positives:
```airl
(let (x 42)
  (if (= x 0)    ;; False positive: "use of moved value 'x'" because = "moved" x
    "zero"
    (+ x 1)))    ;; False positive: x already "moved" by =
```

The Rust compiler's linearity checker uses per-parameter `Ownership` annotations (`Own`, `Ref`, `Mut`, `Copy`) from the AST. g3 needs the same discrimination for builtins.

### Top offenders from supervisor report:
- `walk-defn-clauses` (79 warnings)
- `z3-translate-ast-op` (61 warnings)
- `z3-translate-op` (60 warnings)
- `bc-compile-defns-prefixed-with-proofs` (56 warnings)

These are all functions with many `(if (= op "something") ...)` chains — each `=` call falsely moves `op`.

## Design

### Part A: Non-Consuming Builtin Classification

Add `is-non-consuming-op` to `bootstrap/linearity.airl` that returns `true` for builtins that don't consume their arguments:

**Arithmetic** (all Copy — operate on primitives):
`+`, `-`, `*`, `/`, `%`, `abs`, `min`, `max`, `mod`

**Comparison** (all Copy — read and return Bool):
`=`, `!=`, `<`, `>`, `<=`, `>=`

**Logic** (all Copy — operate on Bool):
`not`, `and`, `or`

**String inspection** (Ref — read string, don't consume):
`string-length`, `string-contains?`, `char-at`, `char-code`, `contains`, `substring`

**List inspection** (Ref — read list structure):
`length`, `empty?`, `head`, `tail`, `at`, `at-or`, `list-contains?`

**Map inspection** (Ref — read map):
`map-has`, `map-get`, `map-get-or`, `map-keys`, `map-values`

**I/O** (Ref — read values to print):
`print`, `println`, `eprint`, `eprintln`, `str`

**Type inspection** (Ref):
`type-of`, `valid`

**Constructors** (these DO consume — Own semantics):
`cons`, `append`, `concat`, `set-at`, `map-set`, `map-new`, `map-from`

### Part B: Modify Call Checker

In `linearity-check-call-args`, when the callee is a known non-consuming builtin, **do not track-move** on symbol arguments — just recurse into them for read-check (verify not already moved, but don't transition to moved):

```airl
;; Current (all args moved):
(ASTSymbol name _ _) (track-move bindings name)

;; Fixed (check callee first):
(ASTSymbol name _ _)
  (if is-non-consuming
    ;; Just verify not already moved, don't consume
    (track-read bindings name)
    ;; Consuming call — move the arg
    (track-move bindings name))
```

Add `track-read` function:
- If state is `"moved"` → emit error (still a real error to read a moved value)
- If state is `"owned"` or `"copy"` → no state change (the value is still available)

### Part C: Callee Name Extraction

The call checker needs to extract the callee name to check `is-non-consuming-op`. The callee may be:
- A string (old format): use directly
- An `ASTSymbol`: extract name
- An `ASTCall` (higher-order): treat as consuming (conservative)

Modify `linearity-check-call` to extract callee name and pass `is-non-consuming` flag to `linearity-check-call-args`.

### Part D: Fix Remaining Genuine Violations

After Part A-C eliminates false positives, run g3 self-compile again and count remaining warnings. Any remaining warnings are either:

1. **Genuine double-moves** — restructure code (e.g., bind to a let variable before reusing)
2. **User-defined function calls** — where the callee is a g3 bootstrap function that uses Ref semantics but the checker doesn't know it

For category 2, add a `is-non-consuming-bootstrap-fn` that covers frequently-called bootstrap helpers if needed. Or accept remaining warnings if they're in functions that are truly consuming.

**Goal: zero warnings in g3 self-compile** (or a documented small number of accepted false positives for complex higher-order patterns).

## Files

- `bootstrap/linearity.airl` — add `is-non-consuming-op`, `track-read`, modify `linearity-check-call`/`linearity-check-call-args`
- No other files need changes

## Testing

- g3 self-compile with linearity in warn mode → dramatically fewer warnings (target: <50, ideally 0)
- Fixpoint must pass (no codegen changes)
- Test: `(let (x (list 1)) (length x) (head x))` → no warning (length and head are non-consuming)
- Test: `(let (x (list 1)) (cons 0 x) (head x))` → warning: cons consumed x, head reads moved value
- Test: `(let (x 42) (= x 0) (+ x 1))` → no warning (= and + are non-consuming on Copy types)

## Bump

Patch — bug fix to the linearity checker (reducing false positives).
