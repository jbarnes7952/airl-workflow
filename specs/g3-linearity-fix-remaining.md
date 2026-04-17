# Spec: Fix Remaining g3 Linearity Warnings (Phase 2)

**Date:** 2026-04-15
**Repo:** AIRL
**Priority:** High (zero-warning target)
**Status:** Ready for implementation
**Depends on:** issue-142 (non-consuming builtin classification)

---

## Context

After issue-142, g3 self-compile produces 686 linearity warnings (down from 1368). They split into two categories:

### Category 1: "branches disagree" (474 warnings)

Pattern: Ok/Err match where Ok arm recurses (consuming accumulators) but Err arm returns early:
```airl
(match (parse-something tokens)
  (Ok result)
    (walk-rest result acc tokens)    ;; acc is consumed (passed to recursive call)
  (Err e)
    (Err e))                          ;; acc is NOT consumed (early return)
;; → "branches disagree on ownership of 'acc': moved in one branch but not the other"
```

This is the **idiomatic Result-handling pattern** in AIRL — the Err arm is an early exit. The value isn't leaked; it's just not used on the error path. The Rust compiler's linearity checker handles this by recognizing that diverging branches (return/error) don't need to agree on ownership.

### Category 2: "use of moved value" (212 warnings)

Pattern: user-defined functions that are actually non-consuming (read-only):
```airl
(let (x (z3-translate-ast-expr ctx (at args 0) param-map int-sort))
  (let (y (z3-translate-ast-expr ctx (at args 1) param-map int-sort))
    ...))
;; → "use of moved value 'param-map'" on second call
;; But z3-translate-ast-expr reads param-map without modifying it
```

Top offenders: `param-map` (46), `source` (26), `name` (25), `bindings` (11), `ch` (6).

## Design

### Part A: Divergent Branch Exemption (fixes 474 warnings)

The Err arm of an Ok/Err match is a divergent exit — the function returns an error and all local state is discarded. The linearity checker should NOT require the Err arm to consume the same values as the Ok arm.

**Implementation:** In `linearity-check-match` (and `linearity-check-if`), detect when a branch is "divergent" — meaning it evaluates to an `(Err ...)` constructor or contains only an error return. When merging branch states, if one branch is divergent, use the non-divergent branch's state as the merged result instead of flagging disagreement.

Divergent branch detection:
- `(Err expr)` — ASTCall with callee "Err" or ASTVariant "Err"
- `(error msg)` — ASTCall with callee "error"

Add `is-divergent-expr` to linearity.airl:
```airl
(defn is-divergent-expr
  :sig [(expr : _) -> Bool]
  :body
    (match expr
      (ASTCall callee _ _ _)
        (let (name : String (match callee (ASTSymbol n _ _) n _ callee))
          (if (= name "Err") true
          (if (= name "error") true
          (if (= name "exit") true
            false))))
      (ASTVariant "Err" _ _ _) true
      _ false))
```

Modify `merge-branch-states-walk`: when comparing two branch states, if the branch that moved the value is the divergent one, DON'T emit a diagnostic — the non-divergent branch's state wins.

Alternatively (simpler): in `linearity-check-match-arms`, if an arm body is divergent, exclude its state from the N-way merge entirely. The divergent arm doesn't contribute to the post-match ownership state because execution doesn't continue past it.

**The simpler approach is better.** Modify `linearity-check-match-arms` to check `is-divergent-expr` on each arm body. If divergent, skip adding its state to the arm-states list.

Similarly for `linearity-check-if`: if the else branch is divergent (Err/error), use only the then branch's state. If the then branch is divergent, use only the else branch's state.

### Part B: Non-Consuming Bootstrap Function List (fixes 212 warnings)

Add `is-non-consuming-bootstrap-fn` for user-defined g3 functions that read their arguments without consuming:

**Z3 bridge functions (all read param-map, ctx, int-sort without consuming):**
`z3-translate-expr`, `z3-translate-ast-expr`, `z3-translate-op`, `z3-translate-ast-op`, `z3-translate-quantifier`, `z3-translate-match-arms`, `z3-translate-pattern-cond`, `z3-translate-match-arm-body`, `z3-translate-ast-let`, `z3-sort-for-type`, `z3-make-named-const`, `z3-verify-function`, `z3-verify-ast`, `z3-apply-uninterpreted`, `z3-is-user-function`

**Parser functions (read source/tokens without consuming):**
`skip-whitespace`, `skip-block-comment`, `skip-line-comment`, `peek-char`, `is-symbol-start?`, `is-symbol-char?`, `is-digit?`, `char-at-pos`

**Compiler functions (read various context without consuming):**
`bc-compile-expr`, `bc-compile-call`, `bc-lookup-local`, `walk-defn-clauses`, `walk-module-clauses`

**Linearity functions (read bindings without consuming):**
`binding-lookup`, `is-copy-type`, `is-non-consuming-op`, `track-read`

Extend `linearity-check-call` to check `is-non-consuming-bootstrap-fn` in addition to `is-non-consuming-op`.

### Part C: Remaining Fixes

After Parts A and B, any remaining warnings should be very few (<20). For each:
- If it's a genuine double-move in bootstrap code, restructure (add a let binding to capture a copy)
- If it's another false positive pattern, document and suppress

**Goal: 0 warnings in g3 self-compile.**

## Files

- `bootstrap/linearity.airl` — add `is-divergent-expr`, `is-non-consuming-bootstrap-fn`, modify `merge-branch-states-walk` and `linearity-check-if`/`linearity-check-match-arms` for divergent exemption

## Testing

- g3 self-compile: 0 warnings (or document remaining)
- Fixpoint must pass
- Test: `(match (parse x) (Ok v) (process v acc) (Err e) (Err e))` → no "branches disagree" on acc
- Test: `(z3-translate-ast-expr ctx expr param-map is) (z3-translate-ast-expr ctx expr2 param-map is)` → no "use of moved value 'param-map'"

## Bump

Patch — continued false positive reduction.
