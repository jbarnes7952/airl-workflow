# Ash Keyboard + Prompt Status (2026-04-02 EOD)

## What works
- AIRLOS kernel boots, 94/95 tests pass
- VGA service renders text (banner appears)
- Keyboard service receives IRQs, translates scancodes correctly
- IPC chain works end-to-end (confirmed by serial traces)
- ash.elf loads from ramdisk, allocator initializes, banner prints

## What doesn't work
- `ash airlos@airlos $` prompt doesn't appear on VGA
- Keyboard input doesn't echo or respond
- `keyboard_read_line()` returns immediately instead of blocking

## Root cause (identified, fix not reliably getting into binary)

Three bugs in `crates/airl-rt/src/airlos.rs` (on `airlos-rt` branch):

1. **`ipc_send()` used SYS_SENDRECV instead of SYS_SEND** — VGA print blocked waiting for reply, causing IPC deadlock. Fix: use SYS_SEND (fire-and-forget).

2. **`ipc_sendrecv()` discarded reply data** — used local buffer, returned only length. Fix: use shared buffer, copy reply out.

3. **`keyboard_read_line()` returned None on empty buffer** — keyboard service replies with 0 bytes when no keys buffered. Function treated this as failure. Fix: yield and retry instead of returning None.

## The build problem

The standalone cross-compilation at `/tmp/airlos-rt-standalone-fixed/` has the correct source but cargo caching makes it unreliable. Multiple clean rebuilds (`rm -rf target`) still produced binaries with old behavior. The `strings` output shows the old error message persisting.

Possible causes:
- Cargo incremental compilation fingerprinting not detecting source changes
- The `cfg(target_os = "airlos")` path compiles but a non-cfg'd fallback in `io.rs` overrides the behavior at link time
- Multiple definitions of `airl_read_line` (one in AIRLOS-cfg'd code, one in default code) with linker choosing the wrong one

## What needs to happen

1. **Move standalone build config into the AIRL repo** — `/tmp` is ephemeral
2. **Verify which `airl_read_line` the linker picks** — `nm` the final ash.elf to check
3. **Consider a feature flag instead of cfg(target_os)** — more reliable than custom JSON target detection
4. **Or: put AIRLOS-specific overrides in airshell's AIRL code** instead of the Rust runtime — call extern-c functions directly from AIRL where the behavior differs

## Key file locations

- Runtime source (with fixes): `/tmp/airlos-rt-standalone-fixed/src/airlos.rs`
- Committed fixes: `~/repos/AIRL` branch `airlos-rt` commits `bf0dfb2` + `48f89b0`
- Target JSON: `~/repos/AIRL/.worktrees/airlos-rt/x86_64-airlos.json`
- Standalone Cargo.toml: `/tmp/airlos-rt-standalone-fixed/Cargo.toml`
- Keyboard debug traces: `~/repos/AIRLOS/.worktrees/worker:airlos:01/keyboard-debug-traces/`
