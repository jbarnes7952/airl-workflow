# Spec: Fix Match Pattern Binding Propagation in Z3 Translator

**Date:** 2026-04-14
**Repo:** AIRL
**Priority:** High (correctness bug)
**Status:** Ready for implementation

---

## Context

In `translate.rs`, the match-to-ITE chain translator handles
`PatternKind::Binding(name)` (line ~840) by setting the condition to `true`
but never adding the bound name to the variable scope for the arm body.

This means `(match x ((y) (+ y 1)))` would fail to translate the body because
`y` is undeclared. The pattern matches everything (correct) but the binding is
lost (bug).

## Design

When a `Binding` pattern is encountered, bind the matched variable name in the
translator's variable map to the discriminant's Z3 value before translating the
arm body. Restore the previous binding (or remove it) after.

For each sort (Int, Bool, Real), in the match translation:

```
PatternKind::Binding(name) => {
    condition = Bool::from_bool(ctx, true);
    // Bind `name` to the discriminant value in scope
    let prev = self.int_vars.insert(name.clone(), discriminant.clone());
    let arm_val = self.translate_int(&arm.body)?;
    // Restore
    match prev {
        Some(v) => self.int_vars.insert(name.clone(), v),
        None => self.int_vars.remove(&name),
    };
    arm_val
}
```

This needs to happen in all three sort-specific match translators
(`translate_match_int`, `translate_match_bool`, `translate_match_real`).

## Testing

- Add unit test: match with binding pattern where arm body references the
  bound variable — should translate successfully and Z3 should prove/disprove
  the contract correctly
- Add unit test: match with binding that shadows an outer variable — the
  inner scope should use the discriminant, outer scope should be restored
