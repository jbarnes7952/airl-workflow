# Spec: Threading Macros `->` and `->>`

**Repo:** `repos/AIRL`  
**Target:** `crates/airl-syntax/src/parser.rs`  
**Bump type:** minor

---

## Problem

Nested function calls accumulate parentheses rapidly. The common patterns of
linear data transformation and chained map updates are hard to read:

```airl
;; 4 levels of nesting for a simple pipeline
(bytes-to-string (bytes-concat-all (flatten (map (fn [w] (be32-to-list w)) hash))) 0 64)

;; Chained map-set is inverted reading order
(map-set (map-set (map-set base "a" x) "b" y) "c" z)
```

## Solution

Add two threading macros as parse-time expansions. No new AST nodes, no
runtime changes — the parser rewrites these forms before evaluation.

### `->` (thread-first)

Inserts the accumulated value as the **first argument** of each step.

```
(-> x (f a b) (g c) h)
```
expands to:
```
(h (g (f x a b) c))
```

Rules:
- Each step is either a symbol `f` (zero extra args) or a list `(f a b ...)` (one or more extra args)
- Symbol step `f` → `(f <acc>)`
- List step `(f a b)` → `(f <acc> a b)`

### `->>` (thread-last)

Inserts the accumulated value as the **last argument** of each step.

```
(->> x (f a b) (g c) h)
```
expands to:
```
(h (g c (f a b x)))
```

Rules:
- Symbol step `f` → `(f <acc>)`  (same as `->`, only one arg position)
- List step `(f a b)` → `(f a b <acc>)`

---

## Examples

**Pipeline (use `->>`):**
```airl
;; Before
(bytes-to-string (bytes-concat-all (flatten (map be32-to-list hash))) 0 64)

;; After — reads in execution order, top to bottom
(->> hash
     (map be32-to-list)
     flatten
     bytes-concat-all
     (bytes-to-string 0 64))
```

Wait — `bytes-to-string` takes `(buf offset len)` so threading last doesn't
fit cleanly. Use `->` when the subject is the first arg:

```airl
(-> hash
    (map be32-to-list)   ;; map: (map fn list) — subject is last, so use ->>
```

In practice, use `->>` for collection pipelines (map/filter/fold), `->` for
object-style updates (map-set, assoc):

```airl
;; map-set chains — use ->
(-> base
    (map-set "airl-only" (has-flag args "--airl-only"))
    (map-set "compiled"  (has-flag args "--compiled"))
    (map-set "c-only"    (has-flag args "--c-only")))

;; collection pipeline — use ->>
(->> words
     (filter vowel-word?)
     (map string-upcase)
     (fold str ""))
```

**SHA-256 hash finalisation:**
```airl
;; Before
(let (hex-parts : List (bytes-to-hex-loop digest 0 32))
     (hex-buf : Bytes (bytes-concat-all hex-parts))
  (bytes-to-string hex-buf 0 64))

;; After
(-> digest
    (bytes-to-hex-loop 0 32)
    bytes-concat-all
    (bytes-to-string 0 64))
```

---

## Implementation

### Location

`crates/airl-syntax/src/parser.rs`, inside `parse_expr`, in the `match head`
block that handles special forms (around line 47):

```rust
"let"   => parse_let_expr(&items[1..], span, diags),
"do"    => parse_do_expr(&items[1..], span, diags),
"match" => parse_match_expr(&items[1..], span, diags),
"->"    => parse_thread_first(&items[1..], span, diags),   // NEW
"->>"   => parse_thread_last(&items[1..], span, diags),    // NEW
```

### `parse_thread_first`

```rust
fn parse_thread_first(items: &[SExpr], span: Span, diags: &mut Diagnostics) -> Result<Expr, Diagnostic> {
    if items.is_empty() {
        return Err(diags.error("-> requires at least one argument", span));
    }
    // Start with the seed expression
    let mut acc = parse_expr(&items[0], diags)?;

    for step in &items[1..] {
        acc = match step {
            // Symbol: (f acc)
            SExpr::Atom(atom) if matches!(atom.kind, AtomKind::Symbol(_)) => {
                let f = parse_expr(step, diags)?;
                Expr { kind: ExprKind::Call(Box::new(f), vec![acc]), span }
            }
            // List (f a b ...): (f acc a b ...)
            SExpr::List(elems, step_span) if !elems.is_empty() => {
                let f = parse_expr(&elems[0], diags)?;
                let mut args = vec![acc];
                for arg in &elems[1..] {
                    args.push(parse_expr(arg, diags)?);
                }
                Expr { kind: ExprKind::Call(Box::new(f), args), span: *step_span }
            }
            _ => return Err(diags.error("-> step must be a symbol or list", step.span())),
        };
    }
    Ok(acc)
}
```

### `parse_thread_last`

Identical to `parse_thread_first` except the insertion position:

```rust
// List (f a b ...): (f a b ... acc)
SExpr::List(elems, step_span) if !elems.is_empty() => {
    let f = parse_expr(&elems[0], diags)?;
    let mut args: Vec<Expr> = elems[1..].iter()
        .map(|a| parse_expr(a, diags))
        .collect::<Result<_, _>>()?;
    args.push(acc);   // <-- last instead of first
    Expr { kind: ExprKind::Call(Box::new(f), args), span: *step_span }
}
```

---

## What does NOT change

- AST: no new `ExprKind` variants
- Bytecode compiler: no changes
- Runtime: no changes
- AOT compiler: no changes
- Type checker: no changes
- `:sig` annotations: `->` in signatures is a lexeme in the sig DSL, not in
  expression position — no conflict (sigs are parsed separately)

---

## Tests

Add to `crates/airl-syntax/src/parser.rs` unit tests and
`crates/airl-runtime/tests/` integration tests:

```airl
;; tests/thread_first.airl
(let (result (-> 1 (+ 2) (+ 3)))
  (assert (= result 6)))

(let (m (-> (map-new)
            (map-set "a" 1)
            (map-set "b" 2)))
  (assert (= (map-get m "a") 1))
  (assert (= (map-get m "b") 2)))

;; Single step
(let (r (-> 5 (+ 1)))
  (assert (= r 6)))

;; Symbol step (no extra args)
(let (r (-> [3 1 2] sort))
  (assert (= r [1 2 3])))
```

```airl
;; tests/thread_last.airl
(let (result (->> [1 2 3 4 5]
                  (filter (fn [x] (> x 2)))
                  (map (fn [x] (* x x)))
                  (fold + 0)))
  (assert (= result 50)))   ;; 9 + 16 + 25

;; Single step
(let (r (->> [3 1 2] sort))
  (assert (= r [1 2 3])))
```

**Error cases:**
- `(->)` with no args → parse error
- `(-> x 42)` step is a literal → parse error

---

## Acceptance Criteria

- `(-> base (map-set "k" v) (map-set "k2" v2))` produces correct map
- `(->> xs (filter pred) (map f))` produces correct list
- Both forms work in `:body` of `defn`
- Both forms work nested inside `let` and `do`
- Error on empty `(->)` or `(->>)`
- Error on non-symbol/non-list step
- `:sig` arrows (`->`) are unaffected
- All existing tests pass

## Bump Type: minor
