# runtime/ — Z M1 C runtime (`zrt`)

OWNER: backend (M1 core); the M2-9a structured-concurrency part of `zrt.h` /
`zrt.c` and `test_zrt_concurrency.c` are owned by the runtime teammate. The C
backend emits one self-contained `.c` translation unit; `pipeline.zig`
compiles it together with `runtime/zrt.c` using `zig cc` and links a single
binary. Generated code `#include "zrt.h"` (`-I runtime`).

## Build & self-check

```bash
export PATH=/home/ZLanguage/.toolchain/bin:$PATH

# The exact -Werror gate required by the task:
zig cc -std=c11 -O2 -Wall -Wextra -Werror -c runtime/zrt.c -o /tmp/zrt.o

# Differential/unit tests for the runtime (SIMD vs naive search, UTF-8, ...):
zig cc -std=c11 -O2 -Wall -Wextra -Werror -pthread runtime/zrt.c runtime/test_zrt.c \
    -I runtime -o /tmp/zrt_test && /tmp/zrt_test
# -> zrt tests: 533 checks, 0 failures

# Structured concurrency (RFC-0009) + bounded channels (RFC-0010) self-test:
zig cc -std=c11 -O2 -Wall -Wextra -Werror -pthread runtime/zrt.c \
    runtime/test_zrt_concurrency.c -I runtime -o /tmp/zrt_conc_test && /tmp/zrt_conc_test
# -> zrt concurrency tests: 220 checks, 0 failures
```

`-pthread` is required when linking a program that uses the concurrency
runtime (the codegen pipeline adds it); it is also the portable way to link
`zrt.c` itself now that it references pthread symbols. The musl static target
used by `z build` (`-target x86_64-linux-musl -static -pthread`) passes the
same self-test.

`zig cc` targets the host CPU by default, so the runtime is additionally
compiled with the AVX2 path on AVX2 hosts (`-mavx2` optional, SSE2 is the
portable baseline). Both `zrt_str_find_at` paths are exercised differentially.

## Exports (contract for stdlib / codegen)

| Symbol | Meaning |
|---|---|
| `zstr` | `{ const uint8_t* ptr; size_t len; }` — Z `str` / `[]const u8` (§13.3) |
| `zrt_panic(zstr)` | zero-alloc, zero-format panic to stderr + `abort()` (§13.5) |
| `zrt_print/println/i/u/f/b/ch` | `@print*` builtins |
| `zrt_alloc/free` | `@alloc`/`@free`, 16-byte aligned |
| `zrt_arena_*` | minimal bump arena (std.mem may use it or its own) |
| `zrt_str_find_simd(zstr, zstr) -> isize` | **canonical team ABI (lead v1.2)**, `-1` = not found |
| `zrt_str_find_naive(zstr, zstr) -> isize` | scalar reference, same ABI |
| `zrt_str_find_at(hay,hlen,needle,nlen,start) -> size_t` | raw-pointer engine, `(size_t)-1` = not found |
| `zrt_str_find_naive_at(...)` | raw-pointer scalar reference |
| `zrt_find/zrt_find_from` | struct wrappers around the above |
| `zrt_str_eq/cmp/starts_with/ends_with/contains/sub/at` | string helpers |
| `zrt_utf8_decode/encode` | UTF-8 helpers |
| `zrt_check_index/zrt_check_slice` | bounds checks used by generated code (never compiled out, §8.4) |
| `zrt_add/sub/mul/div/rem/neg/shl/shr_{i8..i64,u8..u64}` | overflow-checked arithmetic (static inline, §13.4) |
| `zrt_register_errors/zrt_error_name/zrt_error_code` | error-code registry; generated code registers `Program.error_names` |
| `ZRT_ERR_OUT_OF_MEMORY` | reserved `@alloc` failure code `0xFFFF0001` |
| `ZRT_ERR_CANCELLED/THREAD_LIMIT/SPAWN_FAILED` | reserved concurrency codes (`0xFFFF0002/3/4`) |
| `zrt_scope_enter/leave/cancel/check_cancelled` | structured-concurrency scope API (RFC-0009) |
| `zrt_spawn/zrt_detach_spawn` | thread-per-task `spawn`/`detach` carriers |
| `zrt_atomic_i32/i64/bool_{new,add,sub,load,store,xchg,cas}` | SeqCst atomics (scalar typedefs) |
| `zrt_mutex_*/zrt_condvar_*` | mutex/condvar built on pthread, integer opaque handles |
| `zrt_thread_id/thread_limit/thread_count` | runtime thread identity and live-thread accounting |
| `zrt_chan_*` | bounded channel (RFC-0010): new/free/send/recv/try_send/try_recv/close/len/capacity/select2 |
| `zrt_now_ns/zrt_sleep_ns` | monotonic clock (ns) and EINTR-safe relative sleep |
| `ZRT_ERR_CHAN_CLOSED/WOULD_BLOCK/CHAN_INVALID` | reserved channel codes `0xFFFF0005/6/7` |

## Structured concurrency runtime (RFC-0009, M2-9a)

Contract for `scope`/`spawn`/`detach`/cancellation and the `std.sync`
primitives. This is the **v1 transitional carrier**: one OS thread per
`spawn`/`detach`. §10.2's async I/O + bounded worker pool replaces the carrier
in M3; the C ABI below is designed to stay unchanged.

### Semantics

- `zrt_scope_enter()` pushes a scope onto the calling thread's TLS scope stack
  (nesting supported). `zrt_scope_leave()` joins every non-detached task
  spawned into that scope, pops it, releases the runtime resources and returns
  the first recorded child error code (`0` = ok). It is idempotent: a repeated
  `leave` (e.g. a duplicated cleanup path) returns the same error code; the
  struct stays valid until the next `zrt_scope_enter()` on that thread.
- `zrt_spawn(scope, fn, args, args_size)` copies `args` into a runtime heap
  block, starts `fn` on a new thread and appends the task to `scope`. The task
  entry returns `void*`; its low 32 bits are the Z error code (`0` = ok).
- A child returning a non-zero, non-`cancelled` error is recorded as the
  scope's first error (only the first is kept) and sets the scope cancel flag;
  siblings observe it at their cancellation points.
- A child returning the cancellation code is treated as *cancelled*, not
  failed: it neither cancels the scope nor is propagated by `leave`.
- `zrt_detach_spawn(fn, args, args_size)` starts a detached thread: not owned
  by a scope, never joined, error code discarded (the checker requires a
  non-fallible void target, E0712). The args block is runtime-owned and freed
  after the task returns.
- Cancellation is **cooperative**: `zrt_scope_cancel()` only sets the flag;
  tasks poll `zrt_check_cancelled()` (M2-9a's only cancellation point), which
  returns `0` or the cancellation error code. Generated code calls
  `cancel` + `leave` on early exits (`return`/error propagation/`break`/
  `continue` out of the scope), so `defer` still runs after cancellation.
- Cancellation code: `zrt_check_cancelled()` returns the program's registered
  `cancelled` error code when the generated program registered one, else
  `ZRT_ERR_CANCELLED` (`0xFFFF0002`).
- `zrt_thread_id()` returns a runtime-assigned id, unique among live threads
  (main thread included; opaque value, equality only).

### Limits (documented v1 limitations)

1. **One OS thread per `spawn`/`detach`**; 1 MiB stack per task
   (`ZRT_THREAD_STACK`, override at build time). This is a transition carrier,
   not the §10.2 target model; it is not suitable for high-concurrency servers.
2. **Live-thread limit 256** (`ZRT_MAX_THREADS`, override at build time).
   Exceeding it makes `zrt_spawn`/`zrt_detach_spawn` return
   `ZRT_ERR_THREAD_LIMIT` **without creating a thread** (no panic, no silent
   downgrade). Allocation / `pthread_create` failures return
   `ZRT_ERR_SPAWN_FAILED`.
3. **No async runtime, no thread pool, no `async fn`/`await`** (M3).
4. **No Channel/select/backpressure** (M2-9b); blocking I/O gets no
   cancellation points until M2-9b.
5. **No `Send`/`Sync` static checking** yet: sharing state across threads is
   the user's responsibility (`Atomic*`/`Mutex`); M3 adds the static checks.
6. A task that never reaches a cancellation point keeps its scope's `leave`
   blocked — cancellation cannot force-terminate a thread (spec §10.1.2).
7. `zrt_scope_cancel` does not wake `zrt_condvar_wait`; M2-9b channels wire
   wakeups into cancellation.
8. Spawn does **not** promise zero allocation (error paths stay
   allocation-free; `zrt_scope_enter` aborts with a static panic only when the
   scope itself cannot be allocated).
9. Idempotent `leave` keeps the scope struct in a per-thread retired list until
   the next `zrt_scope_enter()`; a stale `leave` across a *new* `enter` is not
   supported.
10. A scope belongs to the thread that entered it: generated code has one
   thread per scope body, so `spawn`/`leave` on the same scope are not expected
   to race across threads (do not use one scope from two threads).

### Z extern mapping

The atomic types are scalar typedefs (`typedef int32_t zrt_atomic_i32;`,
`typedef int64_t zrt_atomic_i64;`, `typedef bool zrt_atomic_bool;`) and all
pointer parameters are non-const, so Z declarations such as
`extern fn zrt_atomic_i32_add(p: &mut i32, d: i32) -> i32;` emit C prototypes
identical to `zrt.h`. Mutex/condvar handles are `uint64_t`
(`zrt_mutex_handle`/`zrt_condvar_handle`, `0` = invalid), so `std.sync` can
hold them in Z `u64` fields. All atomics are **SeqCst** in M2-9a; explicit
memory-order variants are M3 work (§10.3).

### M3 replacement plan

The scope/spawn/cancel ABI is carrier-independent; M3 swaps the
thread-per-task executor for an async runtime + bounded worker pool behind the
same functions (`zrt_spawn` queues a task, `zrt_scope_leave` drives the join,
cancellation propagates into blocking operations). `zrt_atomic_*` and
`zrt_mutex_*` stay as-is.

## Bounded channels + monotonic time (RFC-0010, M2-9b)

Bounded FIFO channels with backpressure, deterministic `select2` and the
monotonic clock helpers used by timeouts/rate limiting. Elements are raw
`elem_size`-byte values copied in/out by the runtime.

### Semantics

- `zrt_chan_new(elem_size, cap)` returns a `uint64_t` opaque handle (`0` =
  failure/invalid). `elem_size >= 1`, `cap` in `1..ZRT_CHAN_MAX_CAP`
  (1,048,576) and `elem_size * cap` must not overflow.
- `zrt_chan_send()` copies one element into the ring and blocks while full
  (backpressure: the producer is slowed down by the consumer);
  `zrt_chan_recv()` copies the oldest element out and blocks while empty (FIFO).
- `zrt_chan_try_send()`/`zrt_chan_try_recv()` never block: full/empty returns
  `ZRT_ERR_WOULD_BLOCK` so overload can be counted (§10.4).
- `zrt_chan_close()` is idempotent and broadcasts both condvars. After close:
  `send`/`try_send` return `ZRT_ERR_CHAN_CLOSED`; `recv`/`try_recv` keep
  draining buffered elements first and return `ZRT_ERR_CHAN_CLOSED` only once
  the ring is empty (§10.1.3.2).
- `zrt_chan_select2(a, b)` waits until a or b is readable, with **a priority**:
  a has data -> `0`; else b has data -> `1`; else a closed+drained -> `CLOSED`;
  else b closed+drained -> `CLOSED`; otherwise wait in 10 ms slices (a-data
  wakes immediately, b is re-checked each slice). Data wins over closed, so a
  closed+drained a with data in b returns `1`. `select2` never consumes an
  element; the caller `recv()`s the selected channel.
- Blocking `send`/`recv`/`select2` wait in 10 ms timed slices and poll
  `zrt_check_cancelled()`: inside a cancelled scope they return the
  cancellation error code within ~10 ms (plus scheduler latency; no extra
  wakeup plumbing). The runtime never drops an element because of
  cancellation — an operation that can complete immediately completes first.
- `zrt_now_ns()` = `CLOCK_MONOTONIC` nanoseconds (never decreases);
  `zrt_sleep_ns()` is an EINTR-safe relative sleep.

### Error codes

| Code | Value | `zrt_error_name` |
|---|---|---|
| `ZRT_ERR_CHAN_CLOSED` | `0xFFFF0005` | `ChannelClosed` |
| `ZRT_ERR_WOULD_BLOCK` | `0xFFFF0006` | `WouldBlock` |
| `ZRT_ERR_CHAN_INVALID` | `0xFFFF0007` | `ChannelInvalid` |

Handle `0` is invalid: element operations return `ZRT_ERR_CHAN_INVALID`;
`free(0)`/`close(0)` are no-ops and `len/capacity` return `0`.

### Z extern mapping

The element buffers are `uint8_t *` (not `void *`, not `const`) so the C
prototypes are byte-identical to the ones codegen emits for Z declarations such
as `extern fn zrt_chan_send(ch: u64, elem: *mut u8) -> i32;` — `std.channel`
casts its `*mut T` temporary buffers to `*mut u8`. Handles are Z `u64`.

### Limits

1. **No element destructors**: the runtime `memcpy`s elements only; heap-owning
   element types are the caller's responsibility (M3 adds an owned message
   type, §10.1.3).
2. **Single-owner teardown**: `zrt_chan_free()` must not run concurrently with
   any use of the handle or with blocked waiters.
3. Fixed two-channel `select2` with explicit priority; there is no `select`
   syntax / dynamic channel set (M3, §10.1.3.3).
4. Cancellation is cooperative and observed at 10 ms slices; no async I/O
   cancellation points (M3).
5. No unbounded channels (spec §10.4 forbids them by default); `cap` is capped
   at `ZRT_CHAN_MAX_CAP` to reject abusive sizes.

## Text search implementation (§8.2)

1. SSE2 baseline: load 16 haystack bytes, broadcast `needle[0]`, `pcmpeqb` +
   `pmovmskb`, iterate candidate bits (`ctz`) and verify with `memcmp`.
2. AVX2 (when built for it): same with 32-byte vectors for long inputs.
3. Scalar `memcmp` reference implementation — used for differential tests and
   as the benchmark's "naive" column.
4. Empty needle returns `start`; needle longer than the remaining haystack and
   `start > hlen` return not-found without reading memory.

Disassembly check: `objdump -d /tmp/zrt.o | grep -E 'pcmpeqb|vcmpeqb'`.

## Static, self-contained binaries

`pipeline.zig` compiles the generated translation unit with
`zig cc -target x86_64-linux-musl -static` so `z build` produces a fully static
ELF (`file build/hello` -> `statically linked`). If static linking is
unavailable on a host, the pipeline falls back to host dynamic linking and
prints a `z: note:` line; it never silently downgrades.

## Generated C quality

The generated C is expected to build warning-free under `-Wall -Wextra`
(no `-Werror` at user build time, but no warnings in practice):

- comparisons are emitted without redundant parentheses,
- generated temps that are intentionally unused get `(void)name;`,
- unused user locals are reported by `z lint` (L0003), not by the C compiler,
- checked arithmetic goes through the `zrt_*` helpers, so no `-Wconversion`
  noise.

`-Wimplicit-function-declaration` is deliberately left enabled — it caught a
real bug during M1 (misspelled `zrt_make`).

## §8.4 safety-check elimination (`--stats`) and ablation (`--ablate-checks`)

`z build --stats` prints per-compilation-unit elimination counters:

```
checks: emitted=N eliminated=M (iter=..,const=..,merge=..,dup=..)
C lines: N
```

* `emitted` = real check-call sites left in the generated C; it is verified against
  the same regex used by `benchmarks/safety` (`zrt_check_index|zrt_check_slice|
  zrt_add_*|zrt_sub_*|zrt_mul_*|zrt_div_*|zrt_shl_*|zrt_shr_*`).
* Implemented eliminations (spec §8.4.3):
  - (1) BCE: `for x in coll` / `while i < @len(base)` induction accesses are
    emitted unchecked; constant indices into fixed arrays are folded (with a
    compile-time E0202 on out-of-range); statically valid slice ranges skip
    `zrt_check_slice` (range merge).
  - (2) overflow: literal constant folding; operand value ranges derived from
    literals/constants and loop induction bounds prove `+ - *` (and some
    `% /`) cannot overflow; loop-invariant aggregate field ranges are refined
    to a fixed point for loops whose body values converge.
  - (3) duplicate `(base,index)` checks are cached per straight-line statement.
  - (6/7) panic paths are `cold`+`noreturn` so the failure branch is laid out
    out-of-line (runtime/zrt.h).
* `--ablate-checks` compiles with `-DZRT_ABLATE_CHECKS`, which degrades bounds
  and checked-arithmetic helpers to plain operations **for the §8.4.2 ablation
  study only**. Spec §8.4.4 forbids shipping such builds: the CLI prints a
  warning, and this mode is never used by default.

Safety-first rule: a check is only removed when the compiler can prove it
redundant. Local value ranges are invalidated on mutation, unknown-bounded
loops keep their checks, and the proof does not cross `&mut` borrows.

## Known limits (M1)

- `@print_f` formats with `%g` (6 significant digits) — M1 has no format spec.
- The runtime is not `no_std`; it uses libc I/O and `malloc` (spec §14.2 M1).
- `zrt_alloc` failure is reported as the reserved `ZRT_ERR_OUT_OF_MEMORY`; M1
  has no concrete error sets.
