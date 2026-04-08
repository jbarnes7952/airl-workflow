# Spec 03: JSON + Base64 Standard Library in AIRL

**Depends on:** Spec 02 (string stdlib)
**Repo:** AIRL (stdlib + builtin removal)
**Bump:** patch
**Removes:** 6 builtins (2 JSON + 4 Base64)

## Goal

Rewrite JSON parsing/serialization and Base64 encoding/decoding in pure AIRL.

## JSON (2 builtins → stdlib/json.airl)

### json-parse
Recursive descent parser. AIRL already has a bootstrap parser for S-expressions — same pattern, different grammar.

```
json-value = json-string | json-number | json-object | json-array | json-bool | json-null
json-object = "{" (json-string ":" json-value ("," json-string ":" json-value)*)? "}"
json-array = "[" (json-value ("," json-value)*)? "]"
```

Returns AIRL values directly: Map for objects, List for arrays, String/Int/Float/Bool/nil for primitives.

### json-stringify
Recursive serializer. Walk the AIRL value tree, emit JSON string.
- Map → `{"key":value, ...}` (keys sorted for determinism)
- List → `[value, ...]`
- String → `"escaped"`
- Int/Float → numeric literal
- Bool → `true`/`false`
- nil → `null`

### Escaping
Must handle: `\"`, `\\`, `\n`, `\t`, `\r`, `\b`, `\f`, `\uXXXX` for non-ASCII.

## Base64 (4 builtins → stdlib/base64.airl)

### base64-encode / base64-encode-bytes
Standard RFC 4648 encoding. 64-entry lookup table + 3-byte-to-4-char loop + padding.

### base64-decode / base64-decode-bytes
Reverse lookup table + 4-char-to-3-byte loop + padding handling.

## Testing

- JSON: round-trip tests (parse then stringify, compare). Nested objects, arrays, Unicode strings, numeric edge cases (0, -1, large ints, floats), empty containers.
- Base64: round-trip tests. Empty input, 1/2/3 byte inputs (padding cases), binary data, known RFC test vectors.
- Regression: AirTraffic and mynameisAIRL use JSON extensively — rebuild and test both.

## Acceptance

- `stdlib/json.airl` and `stdlib/base64.airl` compile with g3
- JSON round-trip: `(= input (json-parse (json-stringify input)))` for all types
- Base64 round-trip: `(= input (base64-decode (base64-encode input)))` for all lengths
- Rust implementations removed from `airl-rt`
- AirTraffic tests pass, mynameisAIRL tests pass
