# Spec: Implicit Partial Application

**Repo:** `repos/AIRL`
**Files:** `crates/airl-rt/src/bytecode_vm.rs`, `crates/airl-rt/src/value.rs`
**Bump type:** minor

## Problem

Wrapper lambdas are the single largest source of unnecessary tokens:

```airl
(map (fn [w] (be32-to-list w)) hash)       ;; fn adds nothing
(map (fn [k] (map-get m k)) (map-keys m))  ;; partially applying map-get
(filter (fn [x] (> x 0)) xs)              ;; partially applying >
```

The `fn` wrapper exists only because AIRL has no way to partially apply a function
or pass a named function where a 1-arg callback is expected.

## Solution

When a function is called with **fewer arguments than its arity**, instead of
erroring, return a **partial closure** that captures the supplied arguments and
awaits the rest.

```airl
;; be32-to-list takes 1 arg — passing it directly works
(map be32-to-list hash)

;; map-get takes 2 args — (map-get m) returns a 1-arg closure
(map (map-get m) (map-keys m))

;; > takes 2 args — (> 0) returns fn[x] -> (> 0 x)? No — see Arg Order below
(filter (< 0) xs)   ;; (< 0 x) means x > 0 — see note
```

### Arg order convention

Partial application fills args **left to right**. This aligns with AIRL's
existing convention that the "subject" is usually the first argument.

For filter/map callbacks which expect a 1-arg function taking the element,
this means designing library functions so the element comes last:
- `(map-get m key)` → `(map-get m)` returns fn that takes a key ✓
- `(> a b)` → `(> 0)` returns fn that takes b, checks `(> 0 b)` = b < 0

Note: this is the standard behavior. Document clearly in the guide.

### Eta-reduction shorthand

When a lambda is exactly `(fn [x] (f x))` — a single-arg wrapper doing nothing
but forwarding — this is already valid as just `f`. Partial application makes
`(fn [w] (be32-to-list w))` → `be32-to-list` work because `be32-to-list` passed
to `map` is now valid as a 1-arg function reference.

## Implementation

### `value.rs` — PartialApp variant

```rust
pub enum RtValue {
    // ... existing variants ...
    PartialApp {
        func: Box<RtValue>,          // the underlying function
        captured_args: Vec<RtValue>, // args supplied so far
        remaining_arity: usize,      // how many more needed
    },
}
```

### `bytecode_vm.rs` — call site handling

In the `Call` instruction handler, after resolving the callee and args:

```rust
fn apply(func: &RtValue, args: Vec<RtValue>, vm: &mut Vm) -> Result<RtValue, VmError> {
    match func {
        RtValue::Closure(c) => {
            let expected = c.arity;
            let supplied = args.len();
            if supplied == expected {
                // Normal call
                vm.call_closure(c, args)
            } else if supplied < expected {
                // Partial application — return a closure
                Ok(RtValue::PartialApp {
                    func: Box::new(func.clone()),
                    captured_args: args,
                    remaining_arity: expected - supplied,
                })
            } else {
                Err(VmError::ArityMismatch { expected, got: supplied })
            }
        }
        RtValue::PartialApp { func, captured_args, remaining_arity } => {
            let mut all_args = captured_args.clone();
            all_args.extend(args);
            apply(func, all_args, vm)  // recurse with full arg list
        }
        RtValue::Builtin(b) => {
            // Builtins: same logic, check b.arity
            apply_builtin(b, args, vm)
        }
        _ => Err(VmError::NotCallable)
    }
}
```

### Builtins

Builtins with known fixed arity (e.g. `map-get`, `map-set`, `at`, `+`, `>`)
support partial application the same way. Variable-arity builtins (`str`, `concat`)
are excluded — they can't be partially applied (no fixed arity to wait for).

## Performance Note

Partial application allocates a `PartialApp` value per partial call. This is
intentionally not optimized — it's sugar for code clarity, not a hot-path
optimization. In tight loops, explicit lambdas may still be preferable.

The AOT compiler may optimize `(map f xs)` where `f` is a partially-applied
known function into a direct loop — but this is a future optimization, not in scope.

## What does NOT change

- Full calls `(f a b c)` where arity matches: zero overhead, no change
- Overarityerror: calling with TOO MANY args still errors
- Variable-arity functions (`str`, `concat`, etc.): excluded, unchanged
- AOT compilation: partial application falls back to interpreted mode for now
  (AOT emits a runtime check; a future pass can inline)

## Tests

```airl
;; Eta-reduction: named function as callback
(assert (= (map be32-to-list [[1 0 0 0]]) [expected-result]))

;; Partial application: 1 of 2 args
(let (get-from-m (map-get {"a" 1 "b" 2}))
  (assert (= (get-from-m "a") 1))
  (assert (= (get-from-m "b") 2)))

;; In map pipeline
(let (m {"x" 10 "y" 20})
  (assert (= (map (map-get m) ["x" "y"]) [10 20])))

;; Chained partial application
(let (add1 (+ 1))
  (assert (= (map add1 [1 2 3]) [2 3 4])))

;; Full call still works normally
(assert (= (+ 1 2) 3))

;; Too many args still errors
;; (+ 1 2 3) => arity error (+ is binary)
```

## Acceptance Criteria

- `(map be32-to-list xs)` works (eta-reduction case)
- `(map-get m)` returns a partial closure, `((map-get m) "key")` returns value
- `(+ 1)` returns a closure, `((+ 1) 2)` returns 3
- Full calls unaffected — no performance regression on `(+ 1 2)`
- Variable-arity builtins (`str`) not affected
- AOT: partial application detected, falls back gracefully

## Bump Type: minor
