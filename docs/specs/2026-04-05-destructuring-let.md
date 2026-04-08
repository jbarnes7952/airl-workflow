# Spec: Destructuring in `let` Bindings

**Repo:** `repos/AIRL`
**Files:** `crates/airl-syntax/src/parser.rs`, `crates/airl-syntax/src/ast.rs`
**Bump type:** minor

## Problem

Sequential destructuring of lists requires one binding per element:

```airl
(let (a (list-nth state 0)) (b (list-nth state 1))
     (c (list-nth state 2)) (d (list-nth state 3))
     (e (list-nth state 4)) (f (list-nth state 5))
     (g (list-nth state 6)) (h (list-nth state 7))
  body)
```

This pattern appears constantly in algorithmic code (SHA-256, merge-sort, any
function that destructures a tuple-like list). 8 elements = 8 lines of boilerplate.

## Solution

Allow list and map destructuring patterns as the binding name in `let`:

### List destructuring

```airl
(let ([a b c d e f g h] state)
  body)
```

Expands to:
```airl
(let (a (at state 0)) (b (at state 1)) (c (at state 2)) (d (at state 3))
     (e (at state 4)) (f (at state 5)) (g (at state 6)) (h (at state 7))
  body)
```

Rest binding with `& rest`:
```airl
(let ([head & tail] lst)
  body)
;; head = (at lst 0), tail = (drop 1 lst)
```

### Map destructuring

```airl
(let ({name age city} person)
  body)
```

Expands to:
```airl
(let (name (map-get person "name"))
     (age  (map-get person "age"))
     (city (map-get person "city"))
  body)
```

Key names become both the binding name and the string key. For aliasing:
```airl
(let ({name :as username, age} person)   ;; binds as `username` not `name`
  body)
```
This is optional — implement the simple case first, aliasing later.

### Type annotations still work

```airl
(let ([a b c] : List state)   ;; type annotation on the whole pattern
  body)
```

## Implementation

### `ast.rs` — new binding pattern type

```rust
pub enum BindingPattern {
    Name(String),                          // existing: (x : T expr)
    ListDestructure(Vec<String>, Option<String>),  // [a b & rest]
    MapDestructure(Vec<String>),           // {name age city}
}

pub struct LetBinding {
    pub pattern: BindingPattern,           // was: pub name: String
    pub type_ann: Option<TypeAnn>,
    pub value: Expr,
    pub span: Span,
}
```

### `parser.rs` — detect destructuring in `parse_let_binding`

`is_let_binding` currently checks if `items[1]` is `:`. Extend to also detect:
- `items[0]` is a `SExpr::List` starting with non-`:` symbols → list destructure
- `items[0]` is a `SExpr::List` starting with `{` (or detected as map pattern) → map destructure

```rust
fn parse_let_binding(sexpr: &SExpr, diags: &mut Diagnostics) -> Result<LetBinding, Diagnostic> {
    match sexpr {
        SExpr::List(items, span) => {
            match &items[0] {
                // List pattern: ([a b c] expr) or ([a b c] : T expr)
                SExpr::List(pattern_items, _) if is_list_pattern(pattern_items) => {
                    parse_list_destructure(pattern_items, &items[1..], *span, diags)
                }
                // Map pattern: ({name age} expr)
                SExpr::List(pattern_items, _) if is_map_pattern(pattern_items) => {
                    parse_map_destructure(pattern_items, &items[1..], *span, diags)
                }
                // Existing: (x : T expr) or (x expr)
                _ => parse_name_binding(items, *span, diags)
            }
        }
        _ => Err(...)
    }
}
```

### Desugaring in the bytecode compiler

In `crates/airl-driver/src/` (or wherever `Let` is lowered), expand
`ListDestructure(names, rest)` into sequential `at` calls:

```rust
ExprKind::Let(bindings, body) => {
    // Expand destructuring bindings first
    let expanded = expand_destructuring(bindings);
    // Then compile as normal let
    compile_let(expanded, body, ctx)
}
```

`expand_destructuring` converts each `ListDestructure([a,b,c], None)` with value `v`
into three `Name` bindings: `a=(at v 0)`, `b=(at v 1)`, `c=(at v 2)`.

The value expression `v` is bound to a gensym first to avoid re-evaluation:
```airl
;; (let ([a b] expr) body) becomes:
;; (let (__d0 expr) (a (at __d0 0)) (b (at __d0 1)) body)
```

## Tests

```airl
;; List destructuring
(let ([a b c] [10 20 30])
  (assert (= a 10))
  (assert (= b 20))
  (assert (= c 30)))

;; Rest binding
(let ([h & t] [1 2 3 4])
  (assert (= h 1))
  (assert (= t [2 3 4])))

;; Map destructuring
(let ({x y} {"x" 1 "y" 2})
  (assert (= x 1))
  (assert (= y 2)))

;; SHA-256 use case
(let ([a b c d e f g h] state)
  (assert (= a (at state 0))))

;; Mixed with normal bindings
(let (n 10)
     ([x y] [1 2])
  (assert (= (+ n x y) 13)))
```

## Acceptance Criteria

- `(let ([a b c] [1 2 3]) (+ a b c))` returns 6
- `(let ([h & t] lst) ...)` binds head and tail correctly
- `(let ({name} m) ...)` binds `name` to `(map-get m "name")`
- Type annotations still work: `(let ([a b] : List lst) ...)`
- Value expression evaluated exactly once (no double evaluation)
- All existing `let` forms unaffected
- Error on pattern/value length mismatch at runtime

## Bump Type: minor
