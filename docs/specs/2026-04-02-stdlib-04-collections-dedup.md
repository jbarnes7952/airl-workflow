# Spec 04: Collections Dedup + Map Wrapper Reduction

**Depends on:** Nothing (can run in parallel with Spec 01)
**Repo:** AIRL (stdlib + builtin removal)
**Bump:** patch
**Removes:** 18 builtins (12 list + 6 map)

## Goal

Many list operations already exist in `stdlib/collections.airl` as AIRL code AND as Rust builtins. Remove the Rust duplicates. Reduce map builtins from 10 → 4 by wrapping the remaining in AIRL.

## List Dedup (12 builtins)

### Already in stdlib (verify and remove Rust version)
Check `stdlib/collections.airl` for existing implementations of:
- `map`, `filter`, `fold`, `find`, `all`, `any`
- `sort`, `zip`, `enumerate`, `flatten`, `reverse`, `concat-lists`

For each: verify the AIRL version works, then remove the Rust builtin from `airl-rt`. If the AIRL version doesn't exist yet, write it.

### Keep as builtins
- `head`, `tail`, `cons`, `append`, `at`, `at-or`, `length`, `take`, `drop` — these are tightly coupled to the list representation (linked list nodes). Keep as intrinsics.
- `empty` — trivial but used as a type predicate, keep.
- `list-contains`, `set-at`, `range`, `list-new` — evaluate whether these can be AIRL.

## Map Wrapper Reduction (6 builtins)

### Keep as intrinsics (4)
- `map-new` — allocates internal BTreeMap
- `map-get` — tree lookup
- `map-set` — tree insert (with COW)
- `map-remove` — tree delete (with COW)

### Rewrite as AIRL wrappers (6)
```airl
(defn map-has
  :sig [(m : Map) (key : String) -> Bool]
  :body (match (map-get-or m key nil)
    ;; if we got nil and key isn't actually nil-valued...
    ;; Actually: implement as try-get pattern
    ...))
```

Actually, `map-has` needs access to the internal structure to distinguish "key exists with nil value" from "key doesn't exist". This may need to stay as a builtin, or `map-get` needs to return a Result.

**Revised plan:**
- `map-keys` → AIRL (iterate and collect)
- `map-values` → AIRL (iterate and collect)
- `map-size` → AIRL (length of keys list)
- `map-from` → AIRL (fold over pairs, calling map-set)
- `map-has` → keep as builtin (needs internal access)
- `map-get-or` → AIRL wrapper around map-get with match on Result

## Testing

- For each removed builtin, run the existing test suite that exercises it
- Run full ecosystem build: every project that uses list/map ops (all of them)
- Specifically test: AIRL_castle (heavy map/list usage), CairLI (list parsing)

## Acceptance

- 12 list builtins removed from `airl-rt`, AIRL versions in stdlib verified
- 5-6 map builtins removed, AIRL wrappers in `stdlib/map.airl`
- All ecosystem projects compile and pass tests
- g3 rebuild succeeds
