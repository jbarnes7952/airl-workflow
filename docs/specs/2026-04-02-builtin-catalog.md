# AIRL Runtime Builtin Catalog

**Date:** 2026-04-02
**Total:** 223 builtins across 15 modules in `crates/airl-rt/src/`

## Summary by Category

| Category | Count | Module(s) |
|----------|-------|-----------|
| I/O (file, network, stdio, shell) | 29 | io.rs, misc.rs |
| String operations | 24 | string.rs, misc.rs |
| Memory/Bytes | 23 | memory.rs, misc.rs |
| List operations | 21 | list.rs |
| Arithmetic/Math | 20 | arithmetic.rs, math.rs, misc.rs |
| System (args, env, time, paths) | 12 | io.rs, misc.rs |
| Type conversion/predicates | 11 | value.rs, math.rs |
| Map operations | 10 | map.rs |
| Comparison/Logic | 10 | comparison.rs, logic.rs |
| Crypto (SHA, HMAC, PBKDF2) | 10 | misc.rs |
| Concurrency (channels, threads) | 9 | thread.rs |
| Compression (gzip, lz4, snappy, zstd) | 8 | misc.rs |
| Bit manipulation | 6 | misc.rs |
| Data structures (variant, closure) | 5 | variant.rs, closure.rs |
| Regex | 4 | misc.rs |
| Error handling | 3 | error.rs |
| JSON | 2 | misc.rs |

## Detailed Listing

### Memory/Bytes (23)

**Reference counting:** airl_value_retain, airl_value_release, airl_value_clone

**Byte construction:** airl_bytes_new, airl_bytes_new_empty, airl_bytes_from_string, airl_bytes_from_int8, airl_bytes_from_int16, airl_bytes_from_int32, airl_bytes_from_int64

**Byte conversion:** airl_bytes_to_string, airl_bytes_to_int16, airl_bytes_to_int32, airl_bytes_to_int64

**Byte operations:** airl_bytes_slice, airl_bytes_concat, airl_bytes_concat_all, airl_random_bytes

**Base64:** airl_base64_encode, airl_base64_encode_bytes, airl_base64_decode, airl_base64_decode_bytes

### Bit Manipulation (6)

airl_bitwise_and, airl_bitwise_or, airl_bitwise_xor, airl_bitwise_shl, airl_bitwise_shr, airl_crc32c

### I/O (29)

**File:** airl_read_file, airl_write_file, airl_append_file, airl_delete_file, airl_file_exists, airl_file_size, airl_file_mtime, airl_rename_file, airl_temp_file

**Directory:** airl_read_dir, airl_create_dir, airl_delete_dir, airl_is_dir, airl_get_cwd, airl_temp_dir

**Stream:** airl_read_line, airl_read_lines, airl_read_stdin, airl_print, airl_println, airl_eprint, airl_eprintln, airl_flush_stdout

**Shell:** airl_shell_exec, airl_shell_exec_with_stdin

**TCP:** airl_tcp_connect, airl_tcp_connect_tls, airl_tcp_listen, airl_tcp_accept, airl_tcp_accept_tls, airl_tcp_recv, airl_tcp_recv_exact, airl_tcp_send, airl_tcp_close, airl_tcp_set_timeout

### Crypto (10)

**SHA:** airl_sha256, airl_sha256_bytes, airl_sha512, airl_sha512_bytes

**HMAC:** airl_hmac_sha256, airl_hmac_sha256_bytes, airl_hmac_sha512, airl_hmac_sha512_bytes

**KDF:** airl_pbkdf2_sha256, airl_pbkdf2_sha512

### Compression (8)

airl_gzip_compress, airl_gzip_decompress, airl_lz4_compress, airl_lz4_decompress, airl_snappy_compress, airl_snappy_decompress, airl_zstd_compress, airl_zstd_decompress

### List (21)

**Construction:** airl_list_new, airl_cons, airl_range

**Access:** airl_head, airl_tail, airl_at, airl_at_or, airl_length, airl_drop, airl_take

**Modification:** airl_append, airl_concat_lists, airl_set_at

**Transform:** airl_reverse_list, airl_flatten, airl_zip, airl_enumerate, airl_filter, airl_map, airl_fold, airl_find, airl_all, airl_any, airl_sort

**Query:** airl_list_contains, airl_empty

### Map (10)

airl_map_new, airl_map_from, airl_map_get, airl_map_get_or, airl_map_has, airl_map_keys, airl_map_values, airl_map_set, airl_map_remove, airl_map_size

### String (24)

**Construction:** airl_str, airl_str_variadic

**Operations:** airl_split, airl_join, airl_substring, airl_replace, airl_trim, airl_format_variadic

**Predicates:** airl_starts_with, airl_ends_with, airl_contains, airl_index_of, airl_string_ci_eq

**Characters:** airl_char_at, airl_char_count, airl_chars, airl_char_code, airl_char_from_code, airl_char_lower, airl_char_upper, airl_char_alpha, airl_char_digit, airl_char_whitespace

**Case:** airl_to_lower, airl_to_upper

**Conversion:** airl_string_to_float

### JSON (2)

airl_json_parse, airl_json_stringify

### System (12)

airl_get_args, airl_getenv, airl_exit, airl_sleep, airl_time_now, airl_format_time, airl_cpu_count, airl_is_absolute, airl_path_filename, airl_path_join, airl_path_parent, airl_path_extension

### Concurrency (9)

**Channels:** airl_channel_new, airl_channel_send, airl_channel_recv, airl_channel_recv_timeout, airl_channel_close, airl_channel_drain

**Threads:** airl_thread_spawn, airl_thread_join, airl_thread_set_affinity

### Regex (4)

airl_regex_match, airl_regex_find_all, airl_regex_split, airl_regex_replace

### Arithmetic/Math (20)

**Basic:** airl_add, airl_sub, airl_mul, airl_div, airl_mod

**Rounding:** airl_ceil, airl_floor, airl_round

**Trig:** airl_sin, airl_cos, airl_tan

**Advanced:** airl_exp, airl_log, airl_sqrt

**Conversion:** airl_int_to_float, airl_float_to_int, airl_float_to_string, airl_int_to_string, airl_int_to_string_radix, airl_string_to_int, airl_parse_int_radix

### Comparison/Logic (10)

**Comparison:** airl_eq, airl_ne, airl_lt, airl_le, airl_gt, airl_ge

**Logic:** airl_and, airl_or, airl_not, airl_xor

### Type/Value (11)

**Constructors:** airl_int, airl_float, airl_bool, airl_nil, airl_unit

**Predicates:** airl_type_of, airl_valid, airl_is_nan, airl_is_infinite, airl_infinity, airl_nan

**Raw access:** airl_as_int_raw, airl_as_bool_raw, airl_as_float_raw

### Data Structures (5)

**Variants:** airl_make_variant, airl_match_tag

**Closures:** airl_make_closure, airl_call_closure

### Error Handling (3)

airl_assert, airl_panic, airl_runtime_error

## Rewritability Analysis

| Tier | Category | Count | Can rewrite in AIRL? | Requires |
|------|----------|-------|---------------------|----------|
| **Never** | Comparison, Logic, Arithmetic, Type/Value, Variants, Closures, Memory (refcount) | ~45 | No — compiler primitives | Always builtins (codegen intrinsics) |
| **Needs unsafe/FFI** | I/O, TCP, Shell, Concurrency, System | ~50 | No — requires OS syscalls | Thin syscall layer + AIRL wrappers |
| **Needs byte-level access** | Bytes, Bit manipulation, String ops | ~53 | Yes, with pointer/byte primitives | `unsafe` block or byte-array intrinsics |
| **Pure algorithmic** | Crypto, Compression, JSON, Regex, Base64, List transforms, Map ops, Math | ~75 | Yes — pure computation | Nothing beyond what AIRL + byte access provides |
