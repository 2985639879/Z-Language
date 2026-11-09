# runtime/ — Z M1 C runtime (`zrt`)

OWNER: backend (M1 core); the M2-9a concurrency, M2-9b channel and M2-10
HTTP-server parts of `zrt.h` / `zrt.c` plus their self-tests are owned by the
runtime teammate. The C backend emits one self-contained `.c` translation
unit; `pipeline.zig` compiles it together with `runtime/zrt.c` using `zig cc`
and links a single binary. Generated code `#include "zrt.h"` (`-I runtime`).

## Build & self-check

```bash
export PATH=/home/ZLanguage/.toolchain/bin:$PATH

# The exact -Werror gate required by the task:
zig cc -std=c11 -O2 -Wall -Wextra -Werror -c runtime/zrt.c -o /tmp/zrt.o

# Differential/unit tests for the runtime (SIMD vs naive search, UTF-8, ...):
zig cc -std=c11 -O2 -Wall -Wextra -Werror -pthread runtime/zrt.c runtime/test_zrt.c \
    -I runtime -o /tmp/zrt_test && /tmp/zrt_test
# -> zrt tests: 533 checks, 0 failures

# Concurrency (RFC-0009) + channels (RFC-0010) + observability (RFC-0012)
# + process/file I/O (RFC-0014) runtime test:
zig cc -std=c11 -O2 -Wall -Wextra -Werror -pthread runtime/zrt.c \
    runtime/test_zrt_concurrency.c -I runtime -o /tmp/zrt_conc_test && /tmp/zrt_conc_test
# -> zrt concurrency tests: 274 checks, 0 failures

# HTTP/1.1 server self-test (RFC-0011, M2-10; loopback raw socket client):
zig cc -std=c11 -O2 -Wall -Wextra -Werror -pthread runtime/zrt.c \
    runtime/test_zrt_http.c -I runtime -o /tmp/zrt_http_test && /tmp/zrt_http_test
# -> zrt http tests: 91 checks, 0 failures

# epoll HTTP reactor self-test (M3-2; 1000 keep-alive, backpressure, legacy fallback):
zig cc -std=c11 -O2 -Wall -Wextra -Werror -pthread runtime/zrt.c \
    runtime/test_zrt_http_epoll.c -I runtime -o /tmp/zrt_http_epoll_test && /tmp/zrt_http_epoll_test
# -> zrt http epoll tests: 36 checks, 0 failures

# M3-3 self-test (pending EPOLLOUT responses, env params, stream API):
zig cc -std=c11 -O2 -Wall -Wextra -Werror -pthread runtime/zrt.c \
    runtime/test_zrt_http_epoll2.c -I runtime -o /tmp/zrt_http_epoll2_test && /tmp/zrt_http_epoll2_test
# -> zrt http epoll2 tests: 52 checks, 0 failures

# M3-5 self-test (multi-reactor: 1000 keep-alive over 2/4 reactors, no fd leaks,
# single-reactor default, ZRT_HTTP_REACTORS clamping):
zig cc -std=c11 -O2 -Wall -Wextra -Werror -pthread runtime/zrt.c \
    runtime/test_zrt_http_multi.c -I runtime -o /tmp/zrt_http_multi_test && /tmp/zrt_http_multi_test
# -> zrt http multi tests: 65 checks, 0 failures

# M3-13 capacity self-test (non-blocking client, default quick 2000 connections;
# ZRT_TEST_C10K=1 runs 10000):
zig cc -std=c11 -O2 -Wall -Wextra -Werror -pthread runtime/zrt.c \
    runtime/test_zrt_http_c10k.c -I runtime -o /tmp/zrt_http_c10k_test && /tmp/zrt_http_c10k_test
# -> c10k: n=2000 connected=2000 ok=2000 ... peak_fd=4007 ... total_ms=298
# -> zrt http c10k tests: 19 checks, 0 failures
# ZRT_TEST_C10K=1 /tmp/zrt_http_c10k_test
# -> c10k: n=10000 connected=10000 ok=10000 ... peak_fd=20007 rss_peak_kb=42248 total_ms=903

# M3-31 headless UI runtime self-test (framebuffer/font/events/error codes):
zig cc -std=c11 -O2 -Wall -Wextra -Werror -pthread runtime/zrt.c \
    runtime/test_zrt_ui.c -I runtime -o /tmp/zrt_ui_test && /tmp/zrt_ui_test
# -> zrt ui tests: 60 checks, 0 failures

# M3-34 X11 backend e2e against the python mock X server (no real X server
# needed; 3 stable runs + headless/fallback checks):
bash runtime/test_x11.sh
# -> x11 tests: 58 passed, 0 failed

# TCP client self-test (M2-21; loopback listener/echo, refused/EOF/timeout):
zig cc -std=c11 -O2 -Wall -Wextra -Werror -pthread runtime/zrt.c \
    runtime/test_zrt_net.c -I runtime -o /tmp/zrt_net_test && /tmp/zrt_net_test
# -> zrt net tests: 47 checks, 0 failures (~5.3 s; includes the 5 s default timeout)

# WebSocket server self-test (RFC 6455, M2-24; SHA-1/accept-key, handshake,
# echo, ping/pong, mask/TOOBIG/close):
zig cc -std=c11 -O2 -Wall -Wextra -Werror -pthread runtime/zrt.c \
    runtime/test_zrt_ws.c -I runtime -o /tmp/zrt_ws_test && /tmp/zrt_ws_test
# -> zrt ws tests: 54 checks, 0 failures

# Generic TCP server self-test (M2-26; listen/accept, timeout, port conflict):
zig cc -std=c11 -O2 -Wall -Wextra -Werror -pthread runtime/zrt.c \
    runtime/test_zrt_tcp.c -I runtime -o /tmp/zrt_tcp_test && /tmp/zrt_tcp_test
# -> zrt tcp tests: 43 checks, 0 failures (~6 s; includes the 5 s accept timeout)

# Cryptographic random bytes self-test (M3-1; getrandom path, lengths, errors):
zig cc -std=c11 -O2 -Wall -Wextra -Werror -pthread runtime/zrt.c \
    runtime/test_zrt_rand.c -I runtime -o /tmp/zrt_rand_test && /tmp/zrt_rand_test
# -> zrt rand tests: 97 checks, 0 failures

# Allocation accounting self-test (M3-4 §9.4; counters/reset/realloc/threads):
zig cc -std=c11 -O2 -Wall -Wextra -Werror -pthread runtime/zrt.c \
    runtime/test_zrt_alloc.c -I runtime -o /tmp/zrt_alloc_test && /tmp/zrt_alloc_test
# -> zrt alloc tests: 18 checks, 0 failures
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
| `zrt_alloc_count/bytes/reset` | §9.4 allocation accounting (volume counters, atomic; M3-4) |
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
| `zrt_wall_clock_ns` | UNIX-epoch wall clock ns (CLOCK_REALTIME, non-strict monotonic; RFC-0012) |
| `zrt_random_u64` | **non-cryptographic** process PRNG (per-thread xorshift64*; RFC-0012; std.rand only) |
| `zrt_random_bytes` | **cryptographically secure** OS random bytes (getrandom/urandom; M3-1; std.crypto) |
| `ZRT_ERR_RAND_IO/RAND_INVALID` | reserved random codes `-4016` (no entropy) / `-4017` (bad args) |
| `zrt_static_slot_get/set` | atomic process-wide pointer slots for std singletons (RFC-0012) |
| `zrt_str_make` | non-inline `zstr` view constructor for local buffers (RFC-0012 bindings) |
| `zrt_set_args/zrt_argc/zrt_arg` | process argv capture for `std.process.args()` (RFC-0014) |
| `zrt_env` | `getenv` view (`{NULL,0}` when absent; non-owning) (RFC-0014) |
| `zrt_exit` | noreturn `exit(code)` (flushes stdio, no Z cleanup) (RFC-0014) |
| `zrt_file_read/write/size/exists` | small whole-file I/O with `ZRT_ERR_FILE_*` (RFC-0014) |
| `zrt_net_connect/send/recv/close/set_timeout` | blocking TCP client with `getaddrinfo` DNS (M2-21) |
| `ZRT_ERR_NET_RESOLVE/CONNECT/IO/INVALID` | reserved TCP client codes `-4006/-4007/-4008/-4009` |
| `zrt_ws_accept_key` | `base64(SHA-1(key + RFC 6455 GUID))` for the 101 handshake |
| `zrt_http_res_upgrade_ws/zrt_http_req_take_conn` | mark the upgrade + write the 101 and hand over the connection fd |
| `zrt_ws_send/recv/close` | RFC 6455 server frames (unmasked out, masked in) |
| `ZRT_ERR_WS_PROTOCOL/TOOBIG/IO/CLOSED` | reserved WebSocket codes `-4010/-4011/-4012/-4013` |
| `zrt_tcp_listen/accept/listen_close/listen_port` | generic blocking TCP listener (M2-26, FastCGI base) |
| `ZRT_ERR_NET_LISTEN/TIMEOUT` | reserved TCP server codes `-4014` (bind/listen failed) / `-4015` (accept deadline) |
| `ZRT_ERR_CHAN_CLOSED/WOULD_BLOCK/CHAN_INVALID` | reserved channel codes `0xFFFF0005/6/7` |
| `zrt_http_server_*` | HTTP/1.1 server (RFC-0011; epoll reactor since M3-2): new/run/stop/bound_addr/bound_port/free/requests/errors |
| `zrt_http_server_accepted/closed/live_conns/reactor_count/queue_rejects` | M3-5 stats extension (multi-reactor aware, additive ABI) |
| `zrt_http_req_*/zrt_http_res_*` | opaque request accessors / response setters for the handler callback |
| `ZRT_ERR_HTTP_INVALID/ADDR/START/STOPPED` | reserved HTTP codes `0xFFFF0008/9/A/B` |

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

## HTTP/1.1 server (RFC-0011, M2-10)

HTTP server used by `std.http` (`serve`/`Router`). **Default since M3-2: an
epoll reactor** (Linux) with a bounded worker pool: the thread calling
`zrt_http_server_run()` owns the event loop (non-blocking listener + all
connections, per-connection request state machine); complete requests are
posted to a bounded queue and `1..64` worker threads (default 4) call the
synchronous handler and write the response. Keep-alive connections return to
the reactor and are **never bound to a worker** (§10.2 direction). The old
blocking accept+worker implementation is preserved as a fallback
(`-DZRT_HTTP_LEGACY` or `ZRT_HTTP_LEGACY=1`, and automatically if epoll is
unavailable).

### Semantics

- `zrt_http_server_new(addr, workers, queue_cap)`: `addr` is a `zstr`
  `"host:port"` (port `0` = kernel-assigned, query the port with
  `zrt_http_server_bound_port`). Returns a `u64` handle (`0` = invalid
  address/bind failure). Uses `SO_REUSEADDR`, so the port can be rebound after
  a graceful stop.
- `zrt_http_server_run(srv, handler, user)` blocks: in epoll mode it runs the
  reactor loop (`epoll_wait` in 100 ms slices), in legacy mode the accept loop
  with a 100 ms `poll` timeout. Both check the stop flag, `SIGINT`/`SIGTERM`
  (installed once) and the calling thread's TLS scope cancellation. It returns
  `0` after a graceful stop, or `ZRT_ERR_CANCELLED` when the scope was
  cancelled (both paths close the listening socket, so the port can be
  rebound).
  `ZRT_ERR_HTTP_START` for a concurrent second run, `ZRT_ERR_HTTP_INVALID` for a
  bad handle, `ZRT_ERR_HTTP_STOPPED` for a server that was already stopped.
- `zrt_http_server_stop()` is idempotent and safe from another thread: it stops
  accepting, drains in-flight/queued requests (workers finish the bounded
  request queue), closes idle keep-alive connections, then unblocks `run()`
  (eventfd wake). `zrt_http_server_free()` must be called after `run()`
  returned.
- Connections use non-blocking reads in the reactor: a per-connection state
  machine parses the request line, headers (`Content-Length` or
  `Transfer-Encoding: chunked` bodies) and keep-alive
  (HTTP/1.1 default unless `Connection: close`; HTTP/1.0 only with an explicit
  `Connection: keep-alive`), at most 100 requests per connection. Idle
  keep-alive connections are closed after 5 s; a stalled partial request gets
  `408` after 5 s. A bounded request queue (see below) overflowing answers
  `503` and closes the connection (backpressure); accepted connections beyond
  the 4096 connection limit get `503` as well.
- Request limits → status: request line 8 KiB / single header 8 KiB / 32 KiB
  total headers / 100 headers → `431`; body > 1 MiB → `413`; malformed
  request/header or missing/duplicate HTTP/1.1 `Host` → `400`; receive timeout
  mid-request → `408`. Every such error bumps `zrt_http_server_errors`; each
  handled request bumps `zrt_http_server_requests`.
- Responses: status line + headers + body with automatic `Date` and `Server`.
  The runtime always knows the body length and emits `Content-Length`; if the
  handler sets `Transfer-Encoding: chunked`, HTTP/1.1 responses use chunked
  framing and HTTP/1.0 responses become close-delimited. HEAD responses keep
  the headers (including `Content-Length`) but never send a body.
  Accepted sockets get `TCP_NODELAY`, and the whole response (headers + body,
  or a complete chunked frame) is written with one `sendmsg` scatter/gather
  call: otherwise Nagle + the client's delayed ACK adds ~40 ms to every
  keep-alive response (measured p50 ≈ 44 ms before, ~0.04 ms/request after;
  the self-test asserts 10 keep-alive round trips < 200 ms).
- Handler: `typedef int (*zrt_http_handler)(uint64_t req, uint64_t res,
  uint8_t *user)`. The `req`/`res` arguments are opaque handles for the
  accessors below. A handler returns `0` after setting the response; a
  non-zero return discards the response, sends `500` and bumps the error
  counter.
- Request accessors (`zrt_http_req_*`) return `zstr` views into per-request
  storage valid until the handler returns: method, path (without query),
  query, version (`11`/`10`/`0`), case-insensitive header lookup
  (`0` found / `1` missing), decoded body (`zstr` + `body_ptr`),
  and a per-request user-context slot (`req_ctx`/`req_set_ctx`, reset to `0`
  for every request; std.Router stores `:param` match pointers there).
- Response setters (`zrt_http_res_status/header/body/body_ptr`) copy the
  values into runtime-owned response storage (repeated calls replace
  status/body and append headers). `Content-Length`, `Transfer-Encoding` and
  `Connection` are runtime-managed; user copies of those are ignored.

### Z extern mapping / ABI

`zstr` by value is used for every string in/out parameter (Z `str` ↔ `zstr`);
pointers are never `const` (Z has no `*const T`) and no `**` parameters are
required: out-parameters are `zstr *` (Z `*mut str`) or primitives. This keeps
the C prototypes generated for Z `extern fn` declarations byte-identical to
`zrt.h` (verified by an ABI probe in the task report). The handler callback is
a plain C function pointer (`Z` `fn (u64, u64, *mut u8) -> i32`).

### M3-2: epoll reactor parameters

- **Mode**: epoll reactor by default; `-DZRT_HTTP_LEGACY` at compile time or
  `ZRT_HTTP_LEGACY=1` in the environment select the old blocking path (also the
  automatic fallback when `epoll_create1`/`eventfd` fail).
- **Workers**: existing `new_server(addr, workers, queue_cap)` keeps its ABI;
  `workers` is the handler worker-pool size (1..64, default 4).
- **Request queue**: bounded, derived from the existing `queue_cap` argument as
  `clamp(queue_cap * 8, 512, 4096)`. The queue holds complete parsed requests;
  overflow answers `503` (documented backpressure).
- **Connections**: max 4096 live connections per server (new connections over
  the limit get `503`); per-connection buffers are allocated on demand and
  released when the connection is idle.
- **Timeouts**: idle keep-alive 5 s (env-tunable, see M3-3); mid-request
  stall 5 s (`408`); M3-3 moves response writes to the reactor's EPOLLOUT
  pending queue, so a slow client no longer holds a worker.
- **WebSocket**: `zrt_http_req_take_conn` detaches the fd from epoll and
  restores blocking mode before the 101 handshake, so the M2-24 WS API works
  unchanged in reactor mode (covered by `test_zrt_ws.c`).
- **Validated**: `runtime/test_zrt_http_epoll.c` — 1000 concurrent keep-alive
  connections (2 rounds × 1000 requests) with `workers=4` all 200 OK; 200 idle
  connections do not stall a single worker; 700-request burst with slow
  handlers on a bounded queue yields 503s; 413 limit unchanged; graceful stop;
  `ZRT_HTTP_LEGACY=1` fallback still serves. Host + musl-static both green.
- **Benchmark** (`benchmarks/http/results.md` "M3-2 epoll reactor"): keep-alive
  500/500 and 1000/100/1000 client threads × workers 4/32 → 0 fails, p99
  8.6–24.9 ms (M2-27 had 2310/4180/810 failures on the same commands).

### M3-3: non-blocking response queue, parameters and streaming

- **EPOLLOUT pending responses**: a worker serializes the whole response
  (headers + body, chunked framing included) into a per-connection buffer of at
  most **8 MiB wire bytes** (`ZRT_HTTP_PENDING_MAX`); the reactor drains it with
  non-blocking `send` and re-arms `EPOLLOUT` on `EAGAIN`. The worker returns to
  the pool immediately, so slow readers no longer occupy a worker (the socket
  `SO_SNDTIMEO` = 5 s is only a fallback). Pending output that cannot drain
  within 5 s, or a response whose wire size exceeds 8 MiB, closes the
  connection and bumps `zrt_http_server_errors`.
- **Parameters** (read in `zrt_http_server_new`, invalid/empty values ignored,
  precedence env > argument > default):
  - `ZRT_HTTP_WORKERS` (1..64) overrides the `workers` argument (default 4);
  - `ZRT_HTTP_MAX_CONNS` (default 65536 since M3-13, clamped 1..1048576) —
    live-connection limit; extra accepted connections receive a minimal `503`
    and are closed;
  - `ZRT_HTTP_IDLE_MS` (default 5000, clamped 100..600000) — idle keep-alive
    timeout; mid-request stalls keep the fixed 5 s `ZRT_EP_READ_DEADLINE_NS`.
- **Streaming API (minimal, §15.2.5)**: `zrt_http_res_stream_begin(res, status,
  content_type)`, `zrt_http_res_stream_write(res, data)`,
  `zrt_http_res_stream_end(res)`. This M3-3 implementation is **bounded
  accumulation, not true chunked streaming**: chunks are appended in memory up
  to 1 MiB and the normal response path then sends them with `Content-Length`.
  `stream_write` never blocks; when the accumulated body would exceed 1 MiB it
  returns `ZRT_ERR_HTTP_BACKPRESSURE` (`0xFFFF000C`, `zrt_error_name` ->
  `HttpBackpressure`) and appends nothing. Existing response setters are
  unchanged.
- **Validated**: `runtime/test_zrt_http_epoll2.c` — with `workers=1` a slow
  client that is not reading a 4 MiB response does not delay a second request
  (served in < 2 s; the 4 MiB body still arrives intact when drained); 1 MiB
  response intact; 8 MiB body + headers (wire > 8 MiB) closes the connection
  and increments the error counter; `ZRT_HTTP_MAX_CONNS=2` accepts 2 and
  rejects the 3rd; `ZRT_HTTP_IDLE_MS=200` closes idle connections;
  `ZRT_HTTP_WORKERS=1` still serves all requests; stream basic path
  (`abcdefghi`) and overflow path (507 + `X-Stream-Error: backpressure`).
  Host + musl-static: 52 checks, 0 failures.

### M3-5: multi-reactor (`ZRT_HTTP_REACTORS`)

Env `ZRT_HTTP_REACTORS` (1..8, default 1, clamped) selects the number of epoll
reactor threads:

- **Reactor 0 runs on the `zrt_http_server_run()` caller thread**; reactors
  1..N-1 get their own threads, epoll set, eventfd wakeup and connection list.
- **Shared listener** (chosen over `SO_REUSEPORT`): all reactors register the
  same non-blocking listening socket with level-triggered `EPOLLIN` and accept
  concurrently; the kernel distributes connections. Thundering-herd wake-ups
  are possible but harmless on loopback; `SO_REUSEPORT` was rejected because
  port 0/address reporting and deterministic tests would get harder.
- **Shared worker pool + bounded request queue**: every reactor enqueues parsed
  requests into the same global queue; any worker may process them, and the
  worker wakes the *owning* reactor through its eventfd for the response
  (EPOLLOUT pending queue). Workers are not pinned to reactors; a connection is
  never bound to a worker. Suggested `reactors <= workers` (default 4 workers);
  the benchmark shows the worker pool + synchronous handler remain the
  bottleneck, so this is IO parallelism, not linear scaling.
- **Graceful stop**: stop flag + broadcast + wake all eventfds; every reactor
  thread and worker thread is joined, in-flight requests drain, all
  connections are closed; single-reactor mode is byte-for-byte the previous
  behaviour (reactor array size 1, no extra threads).
- **Stats** (additive ABI, relaxed atomics): `zrt_http_server_accepted()`,
  `zrt_http_server_closed()`, `zrt_http_server_live_conns()`,
  `zrt_http_server_reactor_count()`, `zrt_http_server_queue_rejects()` (503s
  from a full request queue); existing requests/errors counters unchanged.
- **Validated**: `runtime/test_zrt_http_multi.c` — `ZRT_HTTP_REACTORS=2` and
  `=4`: 1000 concurrent keep-alive connections, burst of 1000 requests + a
  second keep-alive round, all 200 (`live_conns`/`accepted`/`closed`/`requests`
  counters checked), 0 queue rejects; 3 start/stop cycles with 2 reactors leak
  no fds; default single-reactor unchanged; clamping (`99->8`, `0->1`,
  `abc->1`). Host+musl: 65 checks, 0 failures. e2e (`tests/http`, 40×3) and all
  earlier reactor tests stay green.
- **Benchmark** (`benchmarks/http/results.md` "M3-5 multi-reactor"): keep-alive
  500/1000 connections × reactors 1/2/4 (workers=4) all 0 fail; 2 reactors
  improved p99 at 500 (11.1→10.1 ms) and 1000 (9.2→5.8 ms) connections with
  4 reactors noisy at 1000 — reported honestly as client/worker-bound, not
  linear scaling.

### M3-13: 10k connection capacity (`ZRT_HTTP_MAX_CONNS`)

M3-13 validates and fixes the runtime for **10,000 simultaneously-live keep-alive
connections**:

- **Defaults raised (backward compatible)**: `ZRT_HTTP_MAX_CONNS` default
  `4096 -> 65536`; env clamp now `1..1048576` (was `1..65535`), so 10k works
  without setting the env. The listen backlog is `8192` (the kernel caps it at
  `net.core.somaxconn`, 4096 on this host; the non-blocking accept loop keeps
  up regardless). The bounded request queue maps `queue_cap*8` clamped
  `512..16384` (was `..4096`), so a 10k-request burst can be queued without
  honest 503 backpressure.
- **Resources**: one epoll registration per connection (same fd count: listener
  + reactor3 + eventfd + N sockets); per-connection state is lazily allocated
  (`zrt_http_ep_conn` with the parsed-request storage; request/body buffers are
  freed again when the connection returns idle). The `test_zrt_http_c10k.c`
  in-process test needs ~2N fds (client + server) and raises
  `RLIMIT_NOFILE` itself; a real server process needs ~N + small constant.
- **Idle**: the default keep-alive idle timeout is 5 s. For 10k *idle* live
  connections set `ZRT_HTTP_IDLE_MS` high (the capacity test uses 60000 ms);
  this is documented rather than changing the default.
- **Validated (host + musl static, 19 checks)**: quick default 2000 and manual
  `ZRT_TEST_C10K=1` 10000 — all non-blocking connects complete, one `GET
  /hello` per connection returns `200 hello`, `live_conns`/`accepted`/`closed`/
  `requests` counters line up, 0 queue rejects, 0 server errors, `live_conns`
  returns to 0 after clients close, no fd leak after graceful stop, single
  reactor (default). Real full run on this host:
  `n=10000 connected=10000 ok=10000 failed=0 sent=10000 peak_fd=20007
  rss_peak_kb=42248 connect_ms=533 send_ms=134 read_ms=232 total_ms=901`
  (Quick 2000: peak_fd=4007, rss_peak_kb=10308, total_ms=298.)
- **Tooling cross-check** (`bash benchmarks/http/run_c10k.sh`, tooling's asyncio
  probe, server `ZRT_HTTP_MAX_CONNS=12000`, workers=4, reactors=1):
  `ok=10000 fail=0 timeout=0 server_alive=true`; request latency
  p50 13.25 ms / p95 31.53 ms / p99 45.88 ms; results in
  `benchmarks/http/c10k.md`. No refused connections, no crash.
- **Limits**: fd cap (`RLIMIT_NOFILE`) and `net.core.somaxconn` are the outer
  limits; per-connection memory is ~4 KiB of state at 10k idle connections
  (measured ~42 MB total RSS for the in-process client+server test);
  `reactors > 1` is supported (M3-5) but the capacity test uses the default
  single reactor; no io_uring/TLS/HTTP2. The request queue is still bounded, so
  more than 16k simultaneous in-flight requests still get honest 503s.

### Limits

1. Single epoll reactor thread + synchronous handler + fixed worker pool: no
   io_uring, no multi-reactor, no async handler (`std.http` handler stays
   synchronous). Worker response writes are blocking (`SO_SNDTIMEO` 5 s).
   No TLS/HTTP2 (M3); no io_uring. 10,000 simultaneously live sockets are not
   claimed; the verified target is 1000 idle keep-alive connections with 0
   failures. Per-connection pending output is bounded to 8 MiB (memory per
   slow connection), and the stream API is bounded accumulation (1 MiB), not
   true chunked streaming.
2. Idle keep-alive connections are closed after 5 s; graceful stop drains the
   bounded request queue (a slow handler can delay it).
3. `zrt_http_server_free()` must not race with `run()`; stop first.
4. No request/response streaming APIs: bodies are copied into bounded
   per-connection buffers (request ≤ 1 MiB, response ≤ 8 MiB).
5. `Host` validation is basic (exactly one Host header for HTTP/1.1); no
   absolute-URI/authority checks yet.
6. `408` (mid-request stall) is implemented; the reactor tracks per-connection
   deadlines but the self-test does not wait 5 s to exercise it (timing cost);
   the queue-full `503` path is timing-tested.

## Observability runtime helpers (RFC-0012, M2-11)

Small time/randomness/storage primitives used by `std.log`, `std.metrics`,
`std.trace` (and by tests). They do not change any existing API.

- `zrt_wall_clock_ns()` — UNIX-epoch nanoseconds from `CLOCK_REALTIME` for
  calendar/log timestamps. **Not strictly monotonic**: NTP/manual clock steps
  can move it backwards, so durations must keep using `zrt_now_ns()`
  (`CLOCK_MONOTONIC`). If `CLOCK_REALTIME` is unavailable it falls back to
  `MONOTONIC +` a one-time `(wall - monotonic)` offset (computed via
  `pthread_once`), and returns `0` only when both clocks fail.
- `zrt_random_u64()` — non-cryptographic process PRNG for sampling, request
  ids and tests: **xorshift64\*** (period 2^64-1), lock-free and thread-safe.
  Each thread keeps a TLS state, lazily seeded on first use from a process seed
  (splitmix64-mixed wall clock, `getpid()`, a global call counter and the TLS
  address); the process seed itself is published with an atomic CAS.
  Not for tokens/crypto; **not fork-safe** (a child inherits the parent seed;
  reseed in the child if independent streams matter).
- `zrt_str_make(ptr, len)` — non-inline `zstr` (non-owning `{ptr,len}` view)
  constructor for language bindings: Z can hold local `[N]u8` / `[]u8` buffers
  (log lines, Prometheus text, request ids) but cannot cast them to `str` in
  the generated C, so std wraps them with this helper (no copy; the caller owns
  the buffer lifetime; the pointer parameter is non-const because Z has no
  `*const T`).
- `zrt_static_slot_get/set(slot, value)` — 16 process-wide atomic pointer slots
  (`ZRT_STATIC_SLOT_COUNT`; ids `0..15` reserved for std) so `std.log` global
  level and the `std.metrics` singleton can live outside Z (Z has no top-level
  `mutable` globals). Values are opaque `uintptr_t` bit patterns (Z `u64`);
  the runtime never dereferences or frees them and they live for the process
  lifetime. `set()` returns the previous value, enabling a lock-free singleton
  init: `prev = set(slot, new); if (prev != 0) { free(new); }`.
  Out-of-range slots are ignored (`get`/`set` return `0`).

Self-test coverage (in `test_zrt_concurrency.c`): wall clock non-zero/epoch/
non-decreasing/advance across sleep; 1e5 single-thread PRNG draws with no
abnormal repeats + top-bit balance; 4 threads × 1e4 concurrent draws with no
repeats and distinct per-thread streams; static-slot roundtrip/clear/range
handling + a concurrent lock-free claimant test.

## Process args/env/exit + file I/O (RFC-0014, M2-13)

Small OS-facing primitives used by `std.process` and `std.fs` (no third-party
dependencies, no directory traversal/streaming).

- `zrt_set_args(argc, argv)` — codegen calls it once at the start of `main`
  (before any Z code). The argv pointer array is **not copied**; it points at
  the real process argv and must stay valid for the process lifetime, so call
  it before any threads exist. `zrt_argc()` returns the captured count (0 if
  never set) and `zrt_arg(i)` returns a non-owning `zstr` view of `argv[i]`
  (`{NULL,0}` for out-of-range indices or NULL entries).
- `zrt_env(name)` — `getenv` lookup; returns a non-owning view into the
  environment (process lifetime, never copied/freed) or `{NULL,0}` when the
  variable is absent. The name is copied into a 256-byte stack buffer; empty or
  longer names and embedded NULs yield `{NULL,0}`. Environment is read-only in
  M2 (no `setenv`), so the returned pointer is stable.
- `zrt_exit(code)` — noreturn; calls C `exit()`, which flushes stdio. **No Z
  cleanup runs**: M2 has no implicit Drop/global destructors (§4.2.5), and
  `atexit`-style Z hooks do not exist.
- File I/O (whole-file, `fopen/fread/fwrite/stat`, musl-static friendly):
  paths are `zstr` views (copied into a 4096-byte stack buffer internally;
  empty/oversized/embedded-NUL paths → `ZRT_ERR_FILE_INVALID`). Single-file
  limit `ZRT_FILE_MAX_BYTES` = 16 MiB (defensive, prevents OOM from untrusted
  files).
  - `zrt_file_read(path, buf, cap)` → bytes read (>=0) or negative
    `ZRT_ERR_FILE_*`. It reads the whole file only when `size <= cap`;
    otherwise (and when the file exceeds 16 MiB) it returns
    `ZRT_ERR_FILE_TOOBIG` without writing a partial buffer. Files are read
    through `fseek/ftell`/`fread` (regular files).
  - `zrt_file_write(path, buf, len)` → bytes written (== len) or negative
    error; creates/truncates the file; `len > 16 MiB` → TOOBIG.
  - `zrt_file_size(path)` → size (>=0) or negative error (non-regular files →
    IO); `zrt_file_exists(path)` → `1` exists / `0` not found or error.

### File error codes

| Code | Value | `zrt_error_name` |
|---|---|---|
| `ZRT_ERR_FILE_NOTFOUND` | `-4001` | `FileNotFound` |
| `ZRT_ERR_FILE_DENIED` | `-4002` | `FileDenied` |
| `ZRT_ERR_FILE_IO` | `-4003` | `FileIo` |
| `ZRT_ERR_FILE_TOOBIG` | `-4004` | `FileTooBig` |
| `ZRT_ERR_FILE_INVALID` | `-4005` | `FileInvalid` |

`zrt_file_*` returns `int64_t`: `>= 0` is a byte count/size, a negative value is
one of the codes above (`zrt_error_name((uint32_t)code)` renders the name for
logs). The codes are plain negative `int32_t` values (not the reserved
`0xFFFFxxxx` range) because they travel in `int64_t` and `std.fs` compares them
directly.

### Limits

1. Whole-file API only: no streaming, append, seek, directory listing,
   permissions or symlink semantics (M3).
2. 16 MiB per file (read/write/size enforcement is via the read/write calls;
   `size` reports the real size, reads then reject >16 MiB).
3. `argv` is captured by pointer (no copy) and set once before threads; `env`
   is read-only; `exit` skips Z cleanup but flushes stdio.
4. No subprocess/signal APIs (M3).

## TCP client (M2-21)

Minimal blocking TCP client used by `std.net`, the HTTP client and the OTLP
exporter. No TLS, no DNS cache, no non-blocking API (M3).

- `zrt_net_connect(host, port)` — `getaddrinfo(AF_UNSPEC, SOCK_STREAM)` +
  connect; returns an `int64_t` fd (`>= 0`) or a negative `ZRT_ERR_NET_*`
  code. `host` is a `zstr` (IPv4/IPv6 literal or hostname; musl-static DNS
  works). Connect uses a **non-blocking connect + poll with a 5 s deadline**
  (`ZRT_NET_CONNECT_MS`), then switches the fd back to blocking mode and sets
  `SO_RCVTIMEO`/`SO_SNDTIMEO` = 5 s (`ZRT_NET_DEFAULT_MS`) plus `TCP_NODELAY`
  (small request/response protocols).
  Invalid/empty/oversized/NUL-containing host names and `getaddrinfo` failures
  → `ZRT_ERR_NET_RESOLVE`; port 0 → `ZRT_ERR_NET_INVALID`; refused /
  unreachable / connect-timeout → `ZRT_ERR_NET_CONNECT`; socket creation
  failures → `ZRT_ERR_NET_IO`.
- `zrt_net_send(fd, buf, len)` — blocking send-all (EINTR retried,
  `MSG_NOSIGNAL`: no SIGPIPE); returns `len` on success, negative code
  otherwise.
- `zrt_net_recv(fd, buf, cap)` — one blocking recv; returns bytes read,
  `0` = EOF, or a negative code (`SO_RCVTIMEO` expiry → `ZRT_ERR_NET_IO`).
  Callers loop until 0/error to read a whole message.
- `zrt_net_close(fd)` — `close(2)`; returns 0 or a negative code. The handle is
  a raw fd with single-close semantics: do not use it after close (no fd
  registry).
- `zrt_net_set_timeout(fd, ms)` — sets `SO_RCVTIMEO`/`SO_SNDTIMEO`; `ms > 0`
  is the timeout in milliseconds, `ms == 0` disables it (blocking), negative →
  `ZRT_ERR_NET_INVALID`.

### Error codes

| Code | Value | `zrt_error_name` |
|---|---|---|
| `ZRT_ERR_NET_RESOLVE` | `-4006` | `NetResolve` |
| `ZRT_ERR_NET_CONNECT` | `-4007` | `NetConnect` |
| `ZRT_ERR_NET_IO` | `-4008` | `NetIo` |
| `ZRT_ERR_NET_INVALID` | `-4009` | `NetInvalid` |

### Limits

1. No TLS, no HTTP/2, no DNS cache, no connection pool (M3); each connect does
   a fresh `getaddrinfo` (DNS resolution time is bounded by the system
   resolver, **not** by the 5 s connect deadline).
2. Blocking I/O only; no async/event-loop integration (M3). Timeouts come from
   `SO_RCVTIMEO`/`SO_SNDTIMEO`; a timeout in `send`/`recv` surfaces as
   `ZRT_ERR_NET_IO`.
3. Raw fd handles: single close, no lifetime registry — using a closed or
   foreign handle is undefined.
4. No socket options beyond `TCP_NODELAY`/timeouts (no keepalive tuning,
   bind/local address, proxy support).

## WebSocket server (RFC 6455, §15.2, M2-24)

Runtime side of the server `Upgrade: websocket` handshake plus raw frame I/O.
A `std.ws` handler works like this:

```c
zrt_http_res_upgrade_ws(res);      /* mark upgrade (needs HTTP/1.1 + Sec-WebSocket-Key) */
fd = zrt_http_req_take_conn(req);  /* writes 101 + headers, returns the socket fd   */
... zrt_ws_recv / zrt_ws_send loop ...
zrt_ws_close(fd, 1000);            /* close frame + close(fd)                        */
```

### Handshake / upgrade

- `zrt_ws_accept_key(key)` — `base64(SHA-1(key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"))`
  with a self-contained SHA-1 + base64 (no external dependencies). It returns a
  thread-local buffer (28 chars) valid until the next call on the same thread;
  invalid/empty keys return `{NULL, 0}`. RFC 6455 vectors are covered by the
  self-test.
- `zrt_http_res_upgrade_ws(res)` — marks the response as an upgrade; returns
  `ZRT_ERR_WS_PROTOCOL` unless the request is HTTP/1.1 and carries
  `Sec-WebSocket-Key`.
- `zrt_http_req_take_conn(req)` — only valid after `upgrade_ws`. It writes the
  `HTTP/1.1 101 Switching Protocols` response (automatic
  `Upgrade: websocket` / `Connection: Upgrade` /
  `Sec-WebSocket-Accept: ...` unless the handler set those headers, plus every
  handler response header) and **transfers fd ownership to the handler**: the
  HTTP worker then writes no normal response, does not keep-alive and does not
  close the fd. The handler must close it once (typically `zrt_ws_close`).
  Returns the fd (`>= 0`) or a negative `ZRT_ERR_WS_*`/`ZRT_ERR_HTTP_*` code.

### Frame API (raw fd, blocking)

- `zrt_ws_send(fd, opcode, payload, len)` — server frames are unmasked with FIN
  set; opcodes 0/1/2/8/9/10; `len <= ZRT_WS_MAX_PAYLOAD` (1 MiB); control frames
  <= 125 bytes. Returns the payload length or a negative code.
- `zrt_ws_recv(fd, buf, cap, &opcode)` — reads exactly one frame. The client
  MUST mask (else PROTOCOL); RSV != 0, fragmented frames (FIN=0), continuation
  frames and unknown opcodes are rejected with PROTOCOL; a payload > 1 MiB or
  > cap returns TOOBIG *without consuming the frame* (close the connection). A
  close frame is echoed (best effort) and returns CLOSED; TCP EOF returns
  CLOSED; ping/pong are returned to the caller as opcode 9/10 with their
  payload (std answers pongs). Returns the payload length and stores the
  opcode; negative values are error codes.
- `zrt_ws_close(fd, code)` — sends a 2-byte close frame with `code` and closes
  the fd (single close; do not reuse the handle). Returns 0 or `WS_IO`.
- An upgraded fd keeps the HTTP connection settings: `SO_RCVTIMEO`/
  `SO_SNDTIMEO` = 5 s and `TCP_NODELAY`.

### Error codes

| Code | Value | `zrt_error_name` |
|---|---|---|
| `ZRT_ERR_WS_PROTOCOL` | `-4010` | `WsProtocol` |
| `ZRT_ERR_WS_TOOBIG` | `-4011` | `WsTooBig` |
| `ZRT_ERR_WS_IO` | `-4012` | `WsIo` |
| `ZRT_ERR_WS_CLOSED` | `-4013` | `WsClosed` |

### Limits

1. Server side only (no WebSocket client); no `permessage-deflate`/extensions
   (RSV bits rejected), no subprotocol negotiation beyond handler-set headers.
2. **No fragmentation/reassembly**: fragmented messages (FIN=0) and
   continuation frames are rejected with PROTOCOL (M3). Messages must fit the
   1 MiB payload limit.
3. `zrt_ws_recv` reports a received close as CLOSED (its payload/code is not
   exposed); the runtime echoes the close frame. ping/pong payloads are
   surfaced to the caller.
4. Raw fd API: after `take_conn` the handler owns the fd and must close it
   exactly once; using it afterwards is undefined.

## Generic TCP server (M2-26, FastCGI / custom-protocol base)

Blocking listener API for protocols that are not HTTP (`std.fastcgi` and
friends). It complements the `zrt_net_*` client API; accepted connections use
the same `zrt_net_send/recv/close`.

- `zrt_tcp_listen(host, port)` — `getaddrinfo(AF_UNSPEC, SOCK_STREAM,
  AI_PASSIVE)` + `SO_REUSEADDR` + `bind` + `listen(128)`. `host` is a `zstr`
  (IPv4/IPv6 literal or hostname); an **empty host means all interfaces**
  (wildcard, like `":port"`). `port == 0` asks the kernel for an ephemeral
  port (query it with `zrt_tcp_listen_port`). Returns the listen fd (`>= 0`)
  or: `ZRT_ERR_NET_INVALID` (oversized host / embedded NUL),
  `ZRT_ERR_NET_RESOLVE` (getaddrinfo failure), `ZRT_ERR_NET_LISTEN` (bind or
  listen failure, e.g. address already in use), `ZRT_ERR_NET_IO` (socket
  creation failure).
- `zrt_tcp_accept(listen_fd)` — blocking accept with a **5 s deadline**
  (`poll` in 100 ms slices). Returns a connection fd (`>= 0`, configured with
  `SO_RCVTIMEO`/`SO_SNDTIMEO` = 5 s and `TCP_NODELAY`), or
  `ZRT_ERR_NET_TIMEOUT` after the deadline, or `ZRT_ERR_NET_INVALID`/_IO.
  The slices also poll the calling thread's TLS scope cancellation flag: an
  `accept`-loop task inside a cancelled scope returns the cancellation code
  (the listener stays open; close it with `zrt_tcp_listen_close`).
- `zrt_tcp_listen_close(listen_fd)` — close the listener (0 / INVALID / IO).
- `zrt_tcp_listen_port(listen_fd)` — actual bound port (1..65535) or `-1`.
- Accepted connections are closed with `zrt_net_close(conn_fd)`.

### Limits

1. Blocking, one `accept` per call: threading/worker-pool/event-loop policy is
   left to `std` (this is the FastCGI/custom-protocol foundation, not a full
   server framework). No TLS.
2. No `SO_REUSEPORT`, IPv6 dual-stack tuning, Unix-domain sockets or socket
   option knobs beyond `SO_REUSEADDR`/`TCP_NODELAY`/timeouts.
3. `accept` has a fixed 5 s deadline (no per-call timeout parameter); call it
   in a loop for a long-running server.

## Cryptographic random bytes (M3-1, §18.2/§14.1)

The only runtime random source that is safe for security-sensitive uses
(tokens, keys, nonces, salts, session ids — `std.crypto`).

- `zrt_random_bytes(buf, len)` fills `buf` with OS entropy:
  - Linux: the **`getrandom(2)`** syscall (`<sys/random.h>`, works for static
    musl builds; `flags = 0` blocks until the kernel CSPRNG is seeded);
  - fallback: a **non-blocking `/dev/urandom` read loop** when `getrandom` is
    unavailable or fails (e.g. `ENOSYS`);
  - `EINTR` is retried and short reads are looped until the buffer is full.
- Returns `0` on success; `ZRT_ERR_RAND_INVALID` (`-4017`) when `buf == NULL`
  and `len > 0`; `ZRT_ERR_RAND_IO` (`-4016`) when no OS entropy source is
  usable. `len == 0` is a successful no-op (buf may be `NULL`). Errors are
  rendered by `zrt_error_name` as `RandIo` / `RandInvalid`.
- **`zrt_random_u64` stays non-cryptographic** (per-thread xorshift64*,
  RFC-0012) and must only be used by `std.rand` for sampling/jitter/shuffling
  — never for secrets. Security code uses `zrt_random_bytes`.

### Limits

1. No user-space DRBG layer: the OS CSPRNG is used directly (no per-thread
   buffering/CTR-DRBG rewriting); no `RDRAND` path.
2. Linux-only implementation: `getrandom` + `/dev/urandom` fallback. Windows
   `BCryptGenRandom` (and any non-Linux OS source) is M3 work.
3. `getrandom(flags = 0)` may block during early boot until the kernel pool is
   initialized (documented behaviour; no `GRND_NONBLOCK` opted out).
4. The `/dev/urandom` fallback path is not reachable on normal Linux hosts
   (getrandom always exists), so it is code-reviewed but not exercised by the
   self-test.

## Allocation accounting (§9.4, M3-4)

Lightweight, always-on process counters for the Z `@alloc`/`zrt_realloc` path
(e.g. CI "allocation rate didn't regress" gates and `benchmarks/alloc`):

- `zrt_alloc_count()` — number of successful `zrt_alloc()` calls since the last
  reset. `zrt_realloc(NULL, 0, n)` and a growing `zrt_realloc` each count as one
  allocation (of the new size).
- `zrt_alloc_bytes()` — cumulative **allocation volume** in bytes after 16-byte
  alignment rounding. `zrt_free()` does **not** subtract (this is not a
  live-bytes/leak counter).
- `zrt_alloc_reset()` — reset both counters to 0.

Updates use relaxed atomics (`__atomic_add_fetch`), so the counters are safe to
sample from other threads; values are advisory snapshots, not synchronisation.
Only the Z `@alloc`/`zrt_realloc` path is counted: runtime internals that call
`malloc`/`aligned_alloc` directly (HTTP/WS per-connection buffers, arenas, the
epoll reactor bookkeeping) are not included. The `@alloc` path is covered
end-to-end by `benchmarks/alloc/prog.z` (Vec growth / JSON / StringBuilder /
HTTP request buffer) with a `baseline.json` gate: any phase whose count or
bytes exceeds the baseline × 1.10 fails with exit 1.

## Headless UI runtime (M3-31, `docs/ui-runtime-contract.md` §1)

`zrt_ui_*` provides a framebuffer + built-in 5x7 ASCII font + thread-safe input
event ring. **Headless is the default**; an **X11 window backend** is used when
`DISPLAY` is set and `ZRT_UI_HEADLESS` is not (M3-34, see next section). Windows
is M4. `std.gui` wraps it and `.zui emit-z` code targets `std.gui`.

Backend selection: `zrt_ui_open` tries X11 first when `DISPLAY` is set and
`ZRT_UI_HEADLESS` is unset; if the connection/auth/setup fails it silently falls
back to headless and `zrt_ui_error()` reports `ZRT_ERR_UI_X11` (-4035).
`zrt_ui_mode()` returns the backend of the most recent open on the calling
thread: 1 = X11, 0 = headless (also 0 before the first open).

- **Framebuffer**: `w*h` `u32` pixels, row-major, packed `0xAARRGGBB`,
  initialised to transparent black (`0x00000000`). `zrt_ui_open(w,h,title)`
  validates `1 <= w,h <= ZRT_UI_MAX_DIM (4096)` and returns a handle (0 on
  failure; `zrt_ui_error()` reports the TLS last error, 0 = ok).
  `zrt_ui_clear`, `zrt_ui_fill_rect` (clipped to the framebuffer, no-op for
  `w<=0`/`h<=0`), `zrt_ui_pixel` (0 out of bounds).
- **Text**: `zrt_ui_draw_text(ui,x,y,s,rgba,scale)` — built-in original 5x7
  bitmap font for printable ASCII 32..126; non-ASCII bytes render as `'?'`;
  `scale >= 1`, glyph advance `6*scale`, clipped at every edge; `scale < 1` is
  a no-op reported as `ZRT_ERR_UI_SIZE`.
- **Events**: per-UI 64-entry ring + mutex; `zrt_ui_inject_key/key`,
  `zrt_ui_inject_mouse/x,y,buttons`, `zrt_ui_inject_close` (marks closed and
  enqueues a close event). `zrt_ui_poll(ui, zrt_ui_event*)` returns
  1 = event (`kind` 1=key `a=key`, 2=mouse `a=x,b=y,c=buttons`, 3=close),
  0 = empty, -1 = closed/invalid. `zrt_ui_poll_raw(ui, uint8_t*)` is the
  Z-binding variant writing 5 x i32 `[kind,a,b,c,d]`. A full ring drops the
  oldest event.
- **Frames**: `zrt_ui_present()` only increments `zrt_ui_frame_count()` (no
  real display in headless mode).
- **Errors** (documented `-4030..-4039`): `ZRT_ERR_UI_OPEN (-4030)` open
  failure (registry full/OOM), `ZRT_ERR_UI_SIZE (-4031)` invalid size/scale,
  `ZRT_ERR_UI_HANDLE (-4032)` invalid/closed handle, `ZRT_ERR_UI_EVENT (-4033)`
  bad event pointer/ring overflow, `ZRT_ERR_UI_IO (-4034)` backend failure
  (unused in headless), `ZRT_ERR_UI_X11 (-4035)` X11 connect/auth/setup/protocol
  failure (open then falls back to headless). `zrt_error_name` maps
  `UiOpen/UiSize/UiHandle/UiEvent/UiIo/UiX11`.
- **Lifetime/safety**: handles are slot indices (0 = invalid); functions on 0
  or closed handles are no-ops / return 0 (poll returns -1). `inject_*` and
  `poll` are thread-safe; `zrt_ui_close` must not race with other calls on the
  same handle. Up to 64 simultaneously open UIs; the largest framebuffer is
  4096x4096 = 64 MiB.
- **Z binding**: title/text use `zstr` (repo string ABI; the contract's C
  `const char*` is not representable in Z) and events go through
  `zrt_ui_poll_raw(ui, *mut u8)` (the C `zrt_ui_poll` keeps the
  `zrt_ui_event*` prototype for C callers). `std/gui.z` declares exactly these
  signatures.
- **Validated**: `runtime/test_zrt_ui.c` — 60 checks, 0 failures (host and
  musl-static, 3 stable runs): open/size validation + `-4031`, framebuffer
  init/clear/pixel, `fill_rect` clipping (negative/origin, bottom-right,
  w/h<=0), text at scale 1/2, `6*scale` advance, non-ASCII -> `'?'`, clipped
  draws, event order key/mouse/close, closed -> -1, 64-entry ring capacity,
  `poll_raw` layout, `frame_count`, close/no-op/double-close, reopen, 1024x768
  and max 4096x4096 framebuffers, two-thread inject/poll. Headless limits are
  documented above (no X11/Windows until M4).

## X11 window backend (M3-34)

A **minimal X11 protocol client implemented directly in `zrt.c`** (no libX11,
no XCB, no SHM): it speaks the wire protocol over a local Unix socket to show a
real window when a display is available. Headless remains the default and the
fallback.

- **Connection/auth**: `zrt_ui_open` parses `DISPLAY` (`:N`, `unix:N`,
  `localhost:N`; remote TCP displays are rejected), connects to
  `/tmp/.X11-unix/XN`, reads `$XAUTHORITY` or `~/.Xauthority` (binary
  Xauthority format) for a FamilyLocal **MIT-MAGIC-COOKIE-1** entry (first MIT
  cookie as fallback) and sends the little-endian connection setup. No auth
  file → setup is sent without authentication (documented; permissive/mock
  servers accept it).
- **Setup reply**: parses vendor, pixmap formats, first screen and an 24-bit
  TrueColor visual (depth 24 preferred, then depth 32) with its R/G/B masks and
  the server's `maximum_request_length`/image byte order; failure at any step
  closes the socket and falls back to headless with `-4035`.
- **Window**: `InternAtom` (WM_DELETE_WINDOW / WM_PROTOCOLS / UTF8_STRING),
  `CreateWindow` (root, depth, chosen visual, black background), `CreateGC`,
  `ChangeProperty` `WM_NAME` (UTF8_STRING), `ChangeProperty` `WM_PROTOCOLS` =
  `{WM_DELETE_WINDOW}`, `ChangeWindowAttributes` = `SelectInput`
  (Exposure|KeyPress|KeyRelease|ButtonPress|ButtonRelease|StructureNotify) and
  `MapWindow`.
- **present**: converts the `0xAARRGGBB` framebuffer to the server's visual and
  sends `PutImage` (ZPixmap), **chunked into bands** that fit the server's
  maximum request length (real servers cap requests at ~256 KiB). Alpha is
  dropped for 24-bit visuals (documented).
- **poll**: drains pending X11 events non-blocking and maps them into the
  existing `zrt_ui_event`: Expose ignored, `ConfigureNotify` → kind 4 resize
  (a=w,b=h,c=x,d=y), `KeyPress` → kind 1 key (a = X11 keycode), `ButtonPress`
  → kind 2 mouse (a/b = window-relative x/y, c = button, d = state),
  `ClientMessage(WM_PROTOCOLS/WM_DELETE_WINDOW)` → kind 3 close (marks the UI
  closed). `inject_*` events still go to the local queue (tests).
- **close**: best-effort `DestroyWindow`, socket close, image/framebuffer free.
- **Validated**: `bash runtime/test_x11.sh` builds a C probe and runs it 3 times
  against `runtime/x11_mock.py` (a python Unix-socket mock X server with its own
  setup reply, request/sequence assertions, pixel validation and scripted
  Expose/Configure/KeyPress/ButtonPress/WM_DELETE events): **58 checks/passed,
  0 failed** (open via X11, key/mouse/resize/close mapping, frame count,
  CreateWindow/WM_NAME/SelectInput/MapWindow/PutImage(center pixel
  `0x112233`)/DestroyWindow sequence, clean shutdown, 3x stable). It also
  verifies headless fallbacks: no `DISPLAY` → mode 0, `ZRT_UI_HEADLESS=1` wins
  over `DISPLAY`, dead `DISPLAY` → headless + `-4035`.
- **Limits (M3-34)**: validated against the mock, **not a real X server**; no
  SHM/`MIT-SHM`, no compositor/damage/window-manager integration (no
  ConfigureNotify-driven resizing of the framebuffer — the resize event is
  surfaced but the framebuffer size stays fixed), no X font service (built-in
  5x7 only), no input-method/XIM, no multi-screen/DPI/RandR, no Xlib/XCB, no
  keycode→keysym mapping (raw X11 keycodes), 24/32-bit TrueColor visuals only.
  Headless (`ZRT_UI_HEADLESS=1` or no `DISPLAY`) is unchanged.

## Text search implementation (§8.2)

1. SSE2 baseline: load 16 haystack bytes, broadcast `needle[0]`, `pcmpeqb` +
   `pmovmskb`, iterate candidate bits (`ctz`) and verify with `memcmp`.
2. AVX2 (when built for it): same with 32-byte vectors for long inputs.
3. Scalar `memcmp` reference implementation — used for differential tests and
   as the benchmark's "naive" column.
4. Empty needle returns `start`; needle longer than the remaining haystack and
   `start > hlen` return not-found without reading memory.

Disassembly check: `objdump -d /tmp/zrt.o | grep -E 'pcmpeqb|vcmpeqb'`.

Zig std baseline (§8.2.7): `bash benchmarks/text_search/run_zig_baseline.sh`
builds the same corpus/needle set against Zig 0.14.1
`std.mem.indexOfPos` (`zig build-exe -O ReleaseFast`) and writes
`benchmarks/text_search/zig_baseline.md` with GB/s and Z/Zig speedups.
Latest run: short patterns 2/3/4 B are **10.39–11.90×** faster than Zig std
(§8.2.7 requires ≥5×, optimization target 10–20×); see that file for the honest
caveats (build-mode difference, rare-first-byte corpus, single machine).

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
