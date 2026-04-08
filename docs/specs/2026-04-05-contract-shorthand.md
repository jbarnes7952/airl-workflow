# Spec: Contract Shorthand in `defn`

**Repo:** `repos/AIRL`
**Files:** `crates/airl-syntax/src/parser.rs`, `crates/airl-syntax/src/ast.rs`
**Bump type:** minor

## Problem

Every `defn` carries a 4-line contract block even when contracts are trivial:

```airl
(defn map-size
  :sig [(m : _) -> i64]
  :intent "Get the number of entries in a map"
  :requires [(valid m)]           ;; boilerplate
  :ensures [(>= result 0)]        ;; boilerplate
  :body (length (map-keys m)))
```

90% of functions have `(valid <arg>)` in `:requires` and `(valid result)` or a
simple range in `:ensures`. This adds ~50% line overhead to every function definition.

## Solution

Three additions to `defn` syntax, all optional, all backward compatible:

### 1. `:pure` keyword — replaces standard boilerplate

```airl
(defn map-size
  :pure
  :sig [(m : _) -> i64]
  :intent "Get the number of entries in a map"
  :body (length (map-keys m)))
```

`:pure` expands to:
```airl
:requires [(valid m)]          ;; one (valid x) per parameter
:ensures  [(valid result)]
```

Rule: generates `(valid <param>)` for each parameter named in `:sig`, plus
`(valid result)` in `:ensures`.

### 2. `:pre [...]` and `:post [...]` — shorthand for requires/ensures

For when you need custom contracts but want shorter keywords:

```airl
(defn u32
  :sig [(x : i64) -> i64]
  :pre  [(>= x 0)]
  :post [(>= result 0) (<= result 4294967295)]
  :body (bitwise-and x 4294967295))
```

`:pre` is a direct alias for `:requires`.
`:post` is a direct alias for `:ensures`.

Can be combined with `:pure`:
```airl
(defn safe-divide
  :pure
  :sig [(a : i64) (b : i64) -> _]
  :pre  [(not (= b 0))]         ;; extends `:pure`'s generated requires
  :post [(valid result)]
  :body ...)
```

When `:pure` and `:pre`/`:post` are combined, the generated conditions from
`:pure` are merged with the explicit ones.

### 3. `:total` keyword — implies termination

```airl
(defn fibonacci
  :total
  :sig [(n : i64) -> i64]
  :body ...)
```

`:total` means the function terminates for all valid inputs. This is a hint
to the Z3 verifier. Expands to `:requires [(valid n)] :ensures [(valid result)]`
plus a termination annotation in the AST.

## Implementation

### `ast.rs`

```rust
pub struct FnDef {
    pub name: String,
    pub sig: Option<Sig>,
    pub intent: Option<String>,
    pub requires: Vec<Expr>,      // merged from :requires + :pre + :pure expansion
    pub ensures: Vec<Expr>,       // merged from :ensures + :post + :pure expansion
    pub is_pure: bool,            // was :pure declared?
    pub is_total: bool,           // was :total declared?
    pub body: Expr,
    pub span: Span,
}
```

### `parser.rs` — in `parse_defn`

The defn parser already iterates keyword-value pairs. Add handling for:

```rust
":pure"  => { def.is_pure = true; }
":total" => { def.is_total = true; def.is_pure = true; }
":pre"   => { def.requires.extend(parse_contract_list(value, diags)?); }
":post"  => { def.ensures.extend(parse_contract_list(value, diags)?); }
```

After parsing all keywords, if `is_pure`, generate and prepend:
```rust
if def.is_pure {
    let generated_requires = def.sig.as_ref().map(|s| {
        s.params.iter()
            .map(|p| make_valid_expr(&p.name, p.span))
            .collect::<Vec<_>>()
    }).unwrap_or_default();
    def.requires.splice(0..0, generated_requires);
    if def.ensures.is_empty() {
        def.ensures.push(make_valid_expr("result", def.span));
    }
}
```

`:requires` and `:ensures` (long form) continue to work unchanged.

## Migration

Not required — fully backward compatible. Existing code works as-is.

The stdlib can be migrated opportunistically:
- Replace 4-line boilerplate contract blocks with `:pure` where applicable
- Reduces stdlib by approximately 200–300 lines

## Tests

```airl
;; :pure generates valid contracts
(defn double :pure :sig [(x : i64) -> i64] :body (* x 2))
(assert (= (double 5) 10))

;; :pre/:post work
(defn safe-div
  :sig [(a : i64) (b : i64) -> i64]
  :pre  [(not (= b 0))]
  :post [(valid result)]
  :body (/ a b))

;; :pure + :pre merges
(defn bounded
  :pure
  :sig [(x : i64) -> i64]
  :pre  [(>= x 0) (<= x 100)]
  :body x)

;; Old-style still works
(defn old-style
  :sig [(x : i64) -> i64]
  :requires [(valid x)]
  :ensures  [(valid result)]
  :body (* x 2))
```

## Acceptance Criteria

- `:pure` on a 2-param function generates 2 `:requires` entries + 1 `:ensures`
- `:pre`/`:post` accepted as aliases, merged correctly
- `:total` sets termination hint in AST
- `:pure` + `:pre` merges conditions (not overwrite)
- Old `:requires`/`:ensures` syntax unaffected
- All existing tests pass
- Stdlib migration of 5+ functions as proof of concept

## Bump Type: minor
