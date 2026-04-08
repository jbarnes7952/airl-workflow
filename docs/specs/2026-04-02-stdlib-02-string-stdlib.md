# Spec 02: String Standard Library in AIRL

**Depends on:** Spec 01 (byte primitives)
**Repo:** AIRL (stdlib + builtin removal)
**Bump:** minor
**Removes:** 24 builtins

## Goal

Rewrite all 24 string builtins as pure AIRL functions in `stdlib/string.airl`, using the byte-array primitives from Spec 01. Then remove the Rust implementations from `airl-rt`.

## Functions to Rewrite

### Basic operations (6)
- `split` — scan bytes for delimiter, collect substrings
- `join` — concatenate list of strings with separator
- `substring` — bytes-slice with UTF-8 boundary validation
- `replace` — scan-and-rebuild
- `trim` — skip leading/trailing whitespace bytes
- `format-variadic` — string interpolation (may keep as builtin if too complex)

### Predicates (5)
- `starts-with` — compare first N bytes
- `ends-with` — compare last N bytes
- `contains` — substring search (simple scan, not KMP)
- `index-of` — first occurrence byte offset
- `string-ci-eq` — case-insensitive compare (lowercase both, then compare)

### Character operations (10)
- `char-at` — UTF-8 decode at byte index
- `char-count` — count UTF-8 codepoints
- `chars` — split into list of single-char strings
- `char-code` — string → codepoint int
- `char-from-code` — codepoint int → string
- `char-lower`, `char-upper` — ASCII case conversion
- `char-alpha`, `char-digit`, `char-whitespace` — ASCII class predicates

### Case (2)
- `to-lower`, `to-upper` — byte-by-byte ASCII case conversion

### Conversion (1)
- `string-to-float` — may keep as builtin (float parsing is notoriously tricky)

## Design Notes

- Strings in AIRL are UTF-8 byte sequences. All byte operations are valid; character operations must respect UTF-8 boundaries.
- For the initial implementation, ASCII-only is acceptable for case conversion and character class predicates. UTF-8 multi-byte support can be added later.
- `string-to-float` and `format-variadic` are candidates to remain as builtins if the AIRL implementation would be unreliable or excessively complex.

## Testing

For each function:
1. Port the existing Rust test cases (from `airl-rt/src/string.rs`) to AIRL test files
2. Add edge cases: empty strings, single char, Unicode (multi-byte), max length
3. Run regression: compile and test all ecosystem projects that use string ops (all of them)

## Acceptance

- `stdlib/string.airl` contains all 24 functions (or 22 if float/format stay as builtins)
- Existing string-heavy tests pass (CairLI, airl_kafka_cli, AIReqL)
- Rust implementations removed from `airl-rt/src/string.rs`
- g3 rebuild succeeds
