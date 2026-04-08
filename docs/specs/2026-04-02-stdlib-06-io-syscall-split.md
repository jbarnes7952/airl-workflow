# Spec 06: I/O Stdlib + libairl_rt Split

**Depends on:** Spec 01 (extern-c syntax)
**Repo:** AIRL (runtime restructure + stdlib)
**Bump:** minor
**Removes:** ~50 builtins (replaced by extern-c stubs + AIRL wrappers)

## Goal

Split `libairl_rt.a` into core intrinsics and thin syscall stubs. Write AIRL wrappers for all I/O, system, and concurrency functions.

## Architecture

```
AIRL stdlib (stdlib/io.airl, stdlib/net.airl, stdlib/fs.airl, stdlib/sys.airl)
    ↓ extern-c calls
libairl_rt_syscall.a  (~50 thin C functions, one syscall each)
    ↓
OS (Linux POSIX / AIRLOS IPC)
```

## libairl_rt Split

### libairl_rt_core.a (stays as-is, ~45 functions)
- Arithmetic, comparison, logic operators
- Reference counting (retain, release, clone)
- Value constructors (int, float, bool, nil, unit)
- Type predicates (type-of, valid)
- Variant construction/matching
- Closure creation/invocation
- Byte-array intrinsics (from Spec 01)
- List core (head, tail, cons, append, at, length)
- Map core (new, get, set, remove)

### libairl_rt_syscall.a (new, ~50 thin functions)
Each function is 1-5 lines of C: marshal args → syscall → unmarshal result.

**File I/O (9):** sys_read_file, sys_write_file, sys_append_file, sys_delete_file, sys_file_exists, sys_file_size, sys_file_mtime, sys_rename_file, sys_temp_file

**Directory (5):** sys_read_dir, sys_create_dir, sys_delete_dir, sys_is_dir, sys_get_cwd, sys_temp_dir

**Stream (5):** sys_read_line, sys_read_stdin, sys_write_stdout, sys_write_stderr, sys_flush_stdout

**Shell (2):** sys_exec, sys_exec_stdin

**TCP (8):** sys_tcp_connect, sys_tcp_connect_tls, sys_tcp_listen, sys_tcp_accept, sys_tcp_accept_tls, sys_tcp_recv, sys_tcp_send, sys_tcp_close, sys_tcp_set_timeout

**System (7):** sys_get_args, sys_getenv, sys_exit, sys_sleep, sys_time_now, sys_cpu_count, sys_random_bytes

**Concurrency (6):** sys_channel_new, sys_channel_send, sys_channel_recv, sys_channel_close, sys_thread_spawn, sys_thread_join

**Paths (5):** These are pure computation — move to AIRL stdlib entirely (no syscall needed).

## AIRL Wrappers

### stdlib/io.airl
```airl
(extern-c "sys_write_stdout" [(buf : Bytes) (len : Int) -> Int])

(defn print
  :sig [(s : String) -> Unit]
  :requires [(valid s)]
  :ensures []
  :body (let (buf : Bytes (bytes-from-string s))
    (let (_ : Int (sys_write_stdout buf (bytes-length buf)))
      ())))
```

### stdlib/fs.airl
```airl
(extern-c "sys_read_file" [(path : String) -> Any])

(defn read-file
  :sig [(path : String) -> String]
  :requires [(valid path)]
  :ensures [(valid result)]
  :body (match (sys_read_file path)
    (Ok content) content
    (Err e) (panic (str "read-file: " e))))
```

### stdlib/net.airl
TCP wrappers with contracts (validate non-empty host, port range, etc.)

### stdlib/sys.airl
Path operations as pure AIRL (no syscalls needed — just string manipulation):
- `path-join`, `path-parent`, `path-filename`, `path-extension`, `is-absolute`

### stdlib/thread.airl
Channel and thread wrappers.

## Platform Variants

Build produces two syscall archives:
- `libairl_rt_syscall_linux.a` — POSIX implementation (default)
- `libairl_rt_syscall_airlos.a` — AIRLOS IPC implementation (cross-compile)

The AIRL stdlib is identical on both platforms. Only the syscall archive changes.

## Testing

- Each wrapper: unit test with real I/O (file create/read/delete, TCP connect, etc.)
- Full ecosystem rebuild with new library split
- AIRL_castle: TCP-heavy, exercises net.airl thoroughly
- airshell: exercises io.airl (print, read-line)

## Acceptance

- `libairl_rt.a` split into `libairl_rt_core.a` + `libairl_rt_syscall.a`
- AIRL stdlib wrappers in `stdlib/io.airl`, `stdlib/fs.airl`, `stdlib/net.airl`, `stdlib/sys.airl`, `stdlib/thread.airl`
- ~50 Rust builtins removed, replaced by extern-c stubs + AIRL wrappers
- All ecosystem projects compile and pass tests
- g3 rebuild succeeds
