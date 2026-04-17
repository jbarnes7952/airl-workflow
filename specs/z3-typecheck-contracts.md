# Spec: Type-Check Contract Expressions

**Date:** 2026-04-14
**Repo:** AIRL
**Priority:** High
**Status:** Ready for implementation

---

## Context

The type checker (`check_fn` in `checker.rs`) processes function parameters,
body, and return type but completely ignores `f.requires`, `f.ensures`, and
`f.invariants`. Contract expressions bypass type checking entirely.

This means:
- `(requires (> x "hello"))` — comparing int to string — produces no type error
- `(ensures (= result (+ x undeclared_var)))` — referencing an undeclared
  variable — produces no error until Z3 translation or runtime
- Contracts are the ONLY expressions in the language not validated by the type system

## Design

### What to change

In `check_fn` (checker.rs), after binding parameters and before checking the
body, type-check each contract clause:

1. **`:requires` clauses**: Each must type-check as `Bool` in the scope of
   the function's parameters.
2. **`:ensures` clauses**: Each must type-check as `Bool` in the scope of
   the function's parameters PLUS a binding of `result` to the declared
   return type.
3. **`:invariant` clauses**: Same scope as `:ensures` (parameters + `result`).

```rust
// In check_fn, after binding parameters:
for clause in &f.requires {
    let ty = self.check_expr(clause)?;
    self.expect_type(&ty, &Ty::Bool, clause.span, "requires clause")?;
}

// After determining return type, bind `result`:
self.scope.insert("result".to_string(), return_ty.clone());
for clause in &f.ensures {
    let ty = self.check_expr(clause)?;
    self.expect_type(&ty, &Ty::Bool, clause.span, "ensures clause")?;
}
for clause in &f.invariants {
    let ty = self.check_expr(clause)?;
    self.expect_type(&ty, &Ty::Bool, clause.span, "invariant clause")?;
}
self.scope.remove("result");
```

### Edge cases

- `valid(x)` calls — `valid` must be in scope as a builtin returning `Bool`.
  It already is in the untyped builtin registry; it should be added to the
  typed registry with signature `(Any) -> Bool`.
- Quantifier expressions (`forall`, `exists`) — type checker must handle
  these by binding the quantified variables in a nested scope.
- Contract clauses referencing other functions (e.g., `(= (length result) n)`)
  — these already work if `length` is in scope, which it is as a builtin.

### What NOT to change

- Do not change how Z3 handles contracts — type checking is orthogonal
- Do not make contracts mandatory at this point (that's a separate policy)
- Do not type-check module-level verify annotations

## Testing

- Add fixture: `type_errors/contract_type_mismatch.airl` — contract comparing
  int to string, expect type error
- Add fixture: `type_errors/contract_undeclared_var.airl` — contract referencing
  undeclared variable, expect error
- Add fixture: `valid/contract_well_typed.airl` — contracts with correct types,
  should pass
- Verify existing contract fixtures still pass (no regressions)
