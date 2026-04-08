# Spec 01: Byte Array Primitives + extern-c

**Depends on:** Nothing (foundation for all subsequent specs)
**Repo:** AIRL (compiler + runtime)
**Bump:** minor

## Goal

Add 4 byte-array intrinsics and the `extern-c` declaration syntax to the g3 compiler. These are the minimum primitives needed to write the rest of the stdlib in AIRL.

## New Intrinsics

### bytes-alloc
```airl
(bytes-alloc 1024)  ;; → Bytes (1024 zero-filled bytes, linearly owned)
```
- Signature: `(n : Int) -> Bytes`
- Codegen: emit `call airl_bytes_new(n)` — this builtin already exists, just needs to be registered as a compiler intrinsic with this name
- The returned Bytes value is linearly owned (same as today)

### bytes-get
```airl
(bytes-get buf 0)  ;; → Int (0-255)
```
- Signature: `(buf : Bytes) (index : Int) -> Int`
- Codegen: bounds check + load byte
- Panics on out-of-bounds (same as `at` for lists)
- Non-consuming — reads from buf without taking ownership (borrow semantics, same as `length`)

### bytes-set!
```airl
(bytes-set! buf 0 0xFF)  ;; → Bytes (mutated, same linear value)
```
- Signature: `(buf : Bytes) (index : Int) (value : Int) -> Bytes`
- Returns the mutated Bytes value (linear ownership transfer, same pattern as `map-set`)
- COW: if refcount > 1, clone first (same as existing map-set COW optimization)
- Codegen: bounds check + COW check + store byte
- Panics on out-of-bounds

### bytes-length
```airl
(bytes-length buf)  ;; → Int
```
- Signature: `(buf : Bytes) -> Int`
- Already exists as a concept in the runtime — just register it as a named intrinsic

## New Syntax: extern-c

```airl
(extern-c "write" [(fd : Int) (buf : Bytes) (len : Int) -> Int])
```

### Parser change
- New top-level form: `(extern-c <c-name> [<params> -> <return-type>])`
- No `:body`, no `:requires`, no `:ensures`
- Parsed into a new AST node: `ExternDecl { c_name: String, sig: FnSig }`

### Type checker change
- `extern-c` declarations are added to the function environment with their declared signature
- No linearity checking on the body (there is no body)
- Calls to extern-c functions follow normal calling conventions

### Codegen change
- Emit a Cranelift `call` instruction with C ABI to the symbol name
- The linker resolves against `libairl_rt.a` (or any linked archive)
- No wrapper function generated — direct call

### Constraint
- `extern-c` functions cannot have contracts — Z3 can't verify foreign code
- The AIRL wrapper around them is where contracts go

## Implementation

### In the bootstrap compiler (g3 source)

1. **Lexer/Parser:** Add `extern-c` as a recognized form in `bootstrap/parser.airl`
2. **Type checker:** Register extern-c declarations in the function table in `bootstrap/typechecker.airl` (if type checking happens in bootstrap) or in the Rust type checker
3. **Bytecode compiler:** Emit a call to the C symbol for extern-c references
4. **AOT codegen (Cranelift):** Emit `call` with C ABI linkage

### In the Rust host compiler

1. **airl-syntax:** Add `ExternDecl` AST node
2. **airl-types:** Type-check extern-c declarations (signature only)
3. **airl-runtime (AOT):** Register byte intrinsics in the builtin table, emit Cranelift IR for bytes-get/bytes-set!/bytes-alloc/bytes-length
4. **airl-rt:** Ensure the underlying C functions exist (they already do for bytes-alloc via `airl_bytes_new`)

## Testing

1. **bytes-alloc + bytes-get + bytes-set! + bytes-length:**
   ```airl
   (let (buf : Bytes (bytes-alloc 4))
     (let (buf : Bytes (bytes-set! buf 0 65))
       (let (buf : Bytes (bytes-set! buf 1 66))
         (do (assert (= (bytes-get buf 0) 65))
             (assert (= (bytes-get buf 1) 66))
             (assert (= (bytes-length buf) 4))
             (print "PASS\n")))))
   ```

2. **bytes-set! COW:**
   ```airl
   ;; Verify COW when shared
   (let (buf1 : Bytes (bytes-alloc 2))
     (let (buf1 : Bytes (bytes-set! buf1 0 1))
       ;; buf1 has refcount 1, mutation is in-place
       (assert (= (bytes-get buf1 0) 1))))
   ```

3. **extern-c declaration:**
   ```airl
   (extern-c "airl_time_now" [-> Int])
   (let (t : Int (airl_time_now))
     (assert (> t 0)))
   ```

4. **extern-c with args:**
   ```airl
   (extern-c "airl_getenv" [(name : String) -> Any])
   ```

5. **Bounds check panics:**
   ```airl
   (let (buf : Bytes (bytes-alloc 2))
     (bytes-get buf 99))  ;; should panic
   ```

## Acceptance

- g3 compiles programs using `bytes-alloc`, `bytes-get`, `bytes-set!`, `bytes-length`
- g3 compiles programs using `extern-c` declarations
- All existing AOT tests still pass (no regression)
- New tests pass for byte ops and extern-c
