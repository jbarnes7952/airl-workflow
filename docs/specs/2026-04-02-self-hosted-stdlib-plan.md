# Plan: Self-Hosted Standard Library (Option 2)

**Goal:** Reduce AIRL's 223 `extern "C"` builtins to a minimal kernel (~45) by adding language primitives that let the rest be written in pure AIRL.

**Outcome:** Most of the runtime becomes AIRL code — verifiable by Z3, portable across targets, and extensible without recompiling the host toolchain.

## The 223 → 45 Breakdown

| Tier | Count | Fate |
|------|-------|------|
| **Compiler intrinsics** (arithmetic, comparison, logic, type constructors, refcount, variants, closures) | ~45 | Stay as builtins forever — these ARE the language |
| **Syscall wrappers** (file I/O, TCP, threads, channels, shell, system) | ~50 | Thin `extern` declarations + AIRL wrapper libraries |
| **Byte-level algorithms** (string ops, bytes ops, bit manipulation) | ~53 | Rewrite in AIRL once byte/pointer primitives exist |
| **Pure algorithms** (crypto, compression, JSON, regex, base64, list/map transforms) | ~75 | Rewrite in AIRL — no new primitives needed beyond bytes |

## Phase 1: Language Primitives

Add 3 new concepts to the compiler and codegen. These are the minimum needed to write everything else in AIRL.

### 1.1 Byte Arrays as a first-class type

```airl
;; Fixed-size byte array allocation
(let (buf : Bytes (bytes-alloc 1024))
  ;; Read/write individual bytes (zero-indexed)
  (bytes-set! buf 0 0xFF)
  (let (b : Int (bytes-get buf 0))
    ...))
```

**New intrinsics (4):**
- `bytes-alloc` — allocate N bytes, zero-filled
- `bytes-get` — read byte at index → Int (0-255)
- `bytes-set!` — write byte at index (mutating, linear ownership enforced)
- `bytes-length` — length in bytes

These replace the current `airl_bytes_*` family. The existing `Bytes` type becomes a language-level concept rather than an opaque Rust struct.

**Compiler change:** `bytes-set!` is a mutating operation on a linear value. The linearity checker already handles this pattern (same as `map-set` with COW). No ownership model changes needed.

### 1.2 Unsafe syscall FFI

```airl
(extern-c "write" [(fd : Int) (buf : Bytes) (len : Int) -> Int])
```

A declaration-only form — no body, no contract verification. The compiler emits a direct `call` to the C symbol. The linker resolves it against `libairl_rt.a` (which shrinks to just the syscall stubs).

**New syntax (1):**
- `extern-c` — declare an external C function with AIRL-typed signature

**Compiler change:** Parser recognizes `extern-c`. Codegen emits a Cranelift `call` with C ABI. No new IR — it's the same thing builtins already do, just exposed to user code.

**Constraint:** `extern-c` functions cannot have `:requires`/`:ensures` — Z3 can't verify foreign code. The AIRL wrapper around them is where contracts go.

### 1.3 Pointer/address primitives (for AIRLOS only)

```airl
;; Raw memory access — only available with --target *-airlos
(let (vga-buf : Ptr (ptr-from-addr 0xB8000))
  (ptr-write-u16 vga-buf 0 0x0F41))  ;; white 'A' at position 0
```

**New intrinsics (6):**
- `ptr-from-addr` — integer → Ptr (unchecked)
- `ptr-read-u8`, `ptr-read-u16`, `ptr-read-u32` — read from memory
- `ptr-write-u8`, `ptr-write-u16`, `ptr-write-u32` — write to memory

**Gate:** Only available when compiling with `--target *-airlos`. Linux/macOS builds reject `ptr-*` at parse time. This keeps the hosted stdlib safe.

## Phase 2: Core Stdlib in AIRL

Rewrite the pure-algorithmic builtins in AIRL using the Phase 1 primitives. Each becomes a `.airl` file in `stdlib/`.

### Priority order (by ecosystem impact):

**2.1 String operations (24 builtins → stdlib/string.airl)**
- `split`, `join`, `substring`, `replace`, `trim` — all expressible with `bytes-get`/`bytes-set!` once strings are byte arrays
- `starts-with`, `ends-with`, `contains`, `index-of` — simple byte scanning
- Character ops — UTF-8 decode/encode over byte arrays
- **Dependency:** Phase 1.1 (byte arrays)
- **Impact:** Every project uses strings

**2.2 JSON parser/serializer (2 builtins → stdlib/json.airl)**
- Recursive descent parser over byte arrays
- Already have the AIRL bootstrap parser as a reference — same pattern
- **Dependency:** Phase 2.1 (string ops)
- **Impact:** AirTraffic, mynameisAIRL, any MCP server

**2.3 Base64 encode/decode (4 builtins → stdlib/base64.airl)**
- 64-entry lookup table + simple loop
- **Dependency:** Phase 1.1 (byte arrays)
- **Impact:** AIRL_castle (SASL auth)

**2.4 List higher-order functions (12 builtins → already in stdlib)**
- `map`, `filter`, `fold`, `find`, `all`, `any`, `sort`, `zip`, `enumerate`, `flatten`, `reverse`, `concat`
- Most of these are ALREADY in `stdlib/collections.airl` — verify they work and remove the Rust duplicates
- **Dependency:** None
- **Impact:** Immediate builtin count reduction

**2.5 Map operations (10 builtins → stdlib/map.airl)**
- Maps are currently opaque Rust `BTreeMap`. Need to decide: reimplement as AIRL hash map (using byte arrays for buckets), or keep as an intrinsic data structure.
- **Recommendation:** Keep `map-new`, `map-get`, `map-set`, `map-remove` as intrinsics (they're tightly coupled to the value representation). Move `map-keys`, `map-values`, `map-size`, `map-has`, `map-from` to AIRL wrappers.
- **Dependency:** None for wrappers
- **Impact:** Moderate — reduces 10 → 4 builtins

**2.6 Crypto (10 builtins → stdlib/crypto/)**
- SHA-256, SHA-512: pure byte-level computation, well-documented algorithms
- HMAC: trivial wrapper around SHA
- PBKDF2: iterative HMAC
- **Dependency:** Phase 1.1 (byte arrays), Phase 2.1 (bytes ops)
- **Impact:** AIRL_castle (SASL/SCRAM auth)
- **Risk:** Performance. Rust SHA-256 uses SIMD; AIRL version will be slower. Acceptable for auth (not bulk hashing).

**2.7 Compression (8 builtins — DEFER)**
- Gzip, LZ4, Snappy, Zstd are complex algorithms (1000+ lines each in C)
- Writing these in AIRL is possible but not practical in the near term
- **Recommendation:** Keep as `extern-c` declarations. These are the last builtins to migrate.

**2.8 Regex (4 builtins — DEFER)**
- A regex engine is a significant project (~2000 LOC for a basic NFA)
- Lower priority — only used in AIRL_bench and string utilities
- **Recommendation:** Keep as `extern-c` for now

## Phase 3: Syscall Layer

Replace the 50 I/O/system builtins with a two-layer architecture:

```
AIRL code (stdlib/io.airl, stdlib/net.airl, stdlib/fs.airl)
    ↓ calls
extern-c syscall stubs (libairl_rt_syscall.a — ~50 thin C functions)
    ↓ calls
OS (Linux syscalls / AIRLOS IPC)
```

### 3.1 Split libairl_rt.a

Current `libairl_rt.a` is a monolith. Split into:
- **libairl_rt_core.a** (~45 intrinsics: arithmetic, comparison, refcount, closures, variants)
- **libairl_rt_syscall.a** (~50 thin wrappers: just the C→syscall bridge, no logic)

The AIRL stdlib handles all logic (buffering, path manipulation, error wrapping).

### 3.2 AIRL I/O wrappers

```airl
;; stdlib/io.airl
(extern-c "airl_sys_write" [(fd : Int) (buf : Bytes) (len : Int) -> Int])

(defn print
  :sig [(s : String) -> Unit]
  :requires [(valid s)]
  :ensures []
  :body (let (buf : Bytes (bytes-from-string s))
    (let (_ : Int (airl_sys_write 1 buf (bytes-length buf)))
      ())))
```

Contracts go on the AIRL wrapper. The `extern-c` stub is unverified but trivial (one syscall, no logic).

### 3.3 Platform abstraction

The syscall stubs are the ONLY platform-dependent code:
- **Linux:** `libairl_rt_syscall_linux.a` (wraps POSIX)
- **AIRLOS:** `libairl_rt_syscall_airlos.a` (wraps AIRLOS IPC)

Everything above the syscall layer is portable AIRL. This is how you get one stdlib that works on both Linux and AIRLOS.

## Phase 4: Retire Builtins

For each migrated builtin:
1. Add the AIRL implementation to `stdlib/`
2. Add tests (both unit tests in AIRL and regression against the old Rust version)
3. Remove the `extern "C"` function from `airl-rt`
4. Update the AOT compiler's builtin registry
5. Rebuild g3

**Do NOT remove builtins in bulk.** One category at a time, with full test coverage before and after.

## End State

| Layer | Language | Count | Purpose |
|-------|----------|-------|---------|
| Compiler intrinsics | Rust/Cranelift | ~45 | Arithmetic, comparison, refcount, closures, variants, byte primitives |
| Syscall stubs | C | ~50 | Thin OS interface (one function = one syscall) |
| Standard library | AIRL | ~128 | Everything else — strings, JSON, crypto, I/O wrappers, collections |

The compiler intrinsics never change. The syscall stubs are trivial and platform-specific. The standard library is AIRL code — verifiable, portable, and extensible by anyone who can write AIRL.

## Milestones

| # | Milestone | Builtins removed | New primitives |
|---|-----------|-----------------|----------------|
| 1 | Byte array primitives in compiler | 0 | bytes-alloc, bytes-get, bytes-set!, bytes-length |
| 2 | extern-c syntax in compiler | 0 | extern-c declaration |
| 3 | String stdlib in AIRL | -24 | — |
| 4 | JSON stdlib in AIRL | -2 | — |
| 5 | Base64 stdlib in AIRL | -4 | — |
| 6 | List stdlib dedup | -12 | — |
| 7 | Map wrapper reduction | -6 | — |
| 8 | Crypto stdlib in AIRL | -10 | — |
| 9 | libairl_rt split (core + syscall) | 0 | — |
| 10 | I/O stdlib wrappers | -50 | — |
| 11 | Ptr primitives (AIRLOS gate) | 0 | ptr-from-addr, ptr-read/write |
| **Total** | | **-108** | **11 new intrinsics** |

Final state: **223 → 115 builtins** (45 intrinsics + 50 syscall stubs + 20 deferred: compression, regex). The 108 removed become AIRL stdlib code.

## Risks

1. **Performance regression.** AIRL SHA-256 will be slower than Rust+SIMD. Acceptable for auth, not for bulk data. Mitigation: benchmark before removing each Rust builtin; keep `extern-c` fast path for hot paths.

2. **Bootstrap circularity.** If the stdlib is AIRL code compiled by g3, and g3 needs the stdlib to compile... Mitigation: the 45 compiler intrinsics are always available. The stdlib compiles with just intrinsics + previously-compiled stdlib modules (layered bootstrap, same as today).

3. **g3 build time.** Adding ~128 stdlib functions to every compilation increases g3 build time. Mitigation: precompile stdlib to object files, link instead of recompile.

4. **Linear ownership + byte mutation.** `bytes-set!` is a mutating operation. The linearity checker must ensure the byte array isn't aliased when mutated. This already works for map-set with COW — same pattern. But byte-heavy algorithms (crypto, compression) will need careful ownership threading.
