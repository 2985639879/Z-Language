/* zrt.h — Z language C runtime.
 *
 * OWNER: backend teammate (M1 core) / runtime teammate (M2-9a structured
 * concurrency section). Generated C code includes this header; `zig cc`
 * compiles runtime/zrt.c next to the generated translation unit and links the
 * self-contained binary.
 *
 * Contracts (docs/m1-language.md §13):
 *   str        -> { const uint8_t* ptr; size_t len; }        (this header)
 *   !T         -> { uint32_t err; T val; } (generated code); 0 == ok
 *   ?T         -> { bool has; T val; }     (generated code)
 *   panic path -> zero allocation, zero formatting: zrt_panic(static msg)
 *
 * The runtime never calls malloc on error paths, and only calls libc for I/O
 * (fwrite/fputs/abort) and for the allocator builtins (@alloc/@free).
 */
#ifndef ZRT_H
#define ZRT_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ------------------------------------------------------------------------- */
/* Strings and byte slices                                                   */
/* ------------------------------------------------------------------------- */

/* Z `str` / `[]const u8`: borrowed, non-owning byte slice. */
typedef struct zstr {
    const uint8_t *ptr;
    size_t len;
} zstr;

/* Mutable byte slice `[]u8` (also used by generated slice typedefs). */
typedef struct zslice_u8 {
    uint8_t *ptr;
    size_t len;
} zslice_u8;

static inline zstr zstr_make(const uint8_t *ptr, size_t len) {
    zstr s;
    s.ptr = ptr;
    s.len = len;
    return s;
}

/* Non-inline `str` constructor for language bindings (RFC-0012, M2-11): Z can
 * hold a local buffer ([N]u8 / []u8) but cannot cast it to a `str` in the
 * generated C, so std.log/metrics/trace build a `str` view with this helper.
 * Returns {ptr, len} without copying; the caller owns the buffer lifetime.
 * The pointer parameter is non-const on purpose (Z has no `*const T`). */
zstr zrt_str_make(uint8_t *ptr, size_t len);

/* ------------------------------------------------------------------------- */
/* Panic (zero allocation, zero formatting, §13.5)                           */
/* ------------------------------------------------------------------------- */

/* Print `z panic: <msg>` to stderr and abort. Never returns.
 * §8.4.3.6/.7: failure paths are cold and noreturn, so the check branch is
 * laid out out-of-line by the C compiler and never pollutes the hot path. */
#if defined(__clang__) || defined(__GNUC__)
#define ZRT_COLD __attribute__((cold))
#else
#define ZRT_COLD
#endif
void zrt_panic(zstr msg) __attribute__((noreturn)) ZRT_COLD;

void zrt_panic_bounds(void) __attribute__((noreturn)) ZRT_COLD;
void zrt_panic_overflow(void) __attribute__((noreturn)) ZRT_COLD;
void zrt_panic_arithmetic(const char *what) __attribute__((noreturn)) ZRT_COLD;

/* ------------------------------------------------------------------------- */
/* Printing builtins (§7)                                                    */
/* ------------------------------------------------------------------------- */

void zrt_print(zstr s);
void zrt_println(zstr s);
void zrt_print_i(int64_t v);
void zrt_print_u(uint64_t v);
void zrt_print_f(double v);
void zrt_print_b(bool v);
void zrt_print_ch(char v);
void zrt_eprint(zstr s);
/* Print `z: uncaught error: <name>` for a `main` returning `!void`/`!T`. */
void zrt_uncaught_error(uint32_t code);
void zrt_eprintln(zstr s);
/* Flush stdout; stdout is line-buffered only when attached to a terminal. */
void zrt_flush(void);

/* ------------------------------------------------------------------------- */
/* Allocation builtins (§7) — 16-byte aligned, malloc based                  */
/* ------------------------------------------------------------------------- */

void *zrt_alloc(size_t n);        /* NULL on OOM (checked by codegen helper) */
void zrt_free(void *p, size_t n); /* `n` accepted for symmetry, may be 0     */
void *zrt_realloc(void *p, size_t old_n, size_t new_n);

/* §9.4 allocation accounting (M3-4): lightweight, atomically updated process
 * counters for allocation-rate gating/benchmarks.
 *   - zrt_alloc_count(): number of successful zrt_alloc() calls since the last
 *     reset (realloc counts as one allocation of the new size);
 *   - zrt_alloc_bytes(): cumulative *requested* bytes of those allocations
 *     after 16-byte alignment rounding (i.e. allocation volume, NOT live bytes:
 *     zrt_free does not subtract; do not use this as a leak counter);
 *   - zrt_alloc_reset(): resets both counters to 0.
 * Updates use relaxed atomic adds/loads, so the counters are safe to read from
 * other threads (the values are advisory snapshots, not synchronisation). The
 * arena/HTTP/WS internals that call malloc directly are not counted; only the
 * Z `@alloc`/`@free`/zrt_realloc path is. */
uint64_t zrt_alloc_count(void);
uint64_t zrt_alloc_bytes(void);
void zrt_alloc_reset(void);

/* Minimal bump arena over malloc'd chunks (std.mem may use it or its own). */
typedef struct zrt_arena_chunk zrt_arena_chunk;
typedef struct zrt_arena {
    zrt_arena_chunk *head;
    size_t chunk_size;
} zrt_arena;

void zrt_arena_init(zrt_arena *a, size_t chunk_size);
void *zrt_arena_alloc(zrt_arena *a, size_t n);
void zrt_arena_reset(zrt_arena *a);
void zrt_arena_deinit(zrt_arena *a);

/* ------------------------------------------------------------------------- */
/* String helpers                                                            */
/* ------------------------------------------------------------------------- */

bool zrt_str_eq(zstr a, zstr b);
int zrt_str_cmp(zstr a, zstr b);
bool zrt_str_starts_with(zstr hay, zstr prefix);
bool zrt_str_ends_with(zstr hay, zstr suffix);
bool zrt_str_contains(zstr hay, zstr needle);

/* Bounds-checking helpers used by generated code (§13.4: checks always on).
 * zrt_check_index returns the index unchanged after validating i < len.
 * zrt_check_slice validates start <= end <= len and returns start.
 *
 * ZRT_ABLATE_CHECKS is a RESEARCH-ONLY switch for the §8.4.2 ablation study
 * (measuring the cost of safety checks). It MUST NOT be used for production
 * builds: §8.4.4 forbids shipping builds without bounds/overflow checks. */
#if defined(ZRT_ABLATE_CHECKS)
static inline size_t zrt_check_index(size_t i, size_t len) {
    (void)len; /* ablation baseline: no bounds check */
    return i;
}
static inline size_t zrt_check_slice(size_t start, size_t end, size_t len) {
    (void)end;
    (void)len;
    return start; /* ablation baseline: no range check */
}
#else
static inline size_t zrt_check_index(size_t i, size_t len) {
    if (i >= len) zrt_panic_bounds();
    return i;
}
static inline size_t zrt_check_slice(size_t start, size_t end, size_t len) {
    if (start > end || end > len) zrt_panic_bounds();
    return start;
}
#endif

/* Bounds-checked substring `hay[start..end]`; panics on OOB/end<start. */
zstr zrt_str_sub(zstr hay, size_t start, size_t end);
/* Bounds-checked `hay[start..]`. */
zstr zrt_str_from(zstr hay, size_t start);
/* Bounds-checked single byte read. */
uint8_t zrt_str_at(zstr s, size_t i);

/* UTF-8: decode one scalar from p[0..len); returns bytes consumed (1..4) and
 * stores the code point in *cp, or returns 0 on invalid/truncated input. */
size_t zrt_utf8_decode(const uint8_t *p, size_t len, uint32_t *cp);
/* UTF-8 encode cp into dst[0..cap); returns bytes written, 0 if it does not fit. */
size_t zrt_utf8_encode(uint32_t cp, uint8_t *dst, size_t cap);

/* ------------------------------------------------------------------------- */
/* Text search (§8.2): SIMD fast path + scalar reference                     */
/* ------------------------------------------------------------------------- */

/* Canonical team ABI (lead decision v1.2): `str` is passed as the C struct
 * above, result is `isize` (ptrdiff_t): byte index or -1 when not found. */
ptrdiff_t zrt_str_find_simd(zstr hay, zstr needle);
ptrdiff_t zrt_str_find_naive(zstr hay, zstr needle);

/* Raw-pointer engines, exported for differential tests and benchmarks.
 * Return the first occurrence at or after `start`, or (size_t)-1. */
size_t zrt_str_find_at(const uint8_t *hay, size_t hlen,
                       const uint8_t *needle, size_t nlen, size_t start);
size_t zrt_str_find_naive_at(const uint8_t *hay, size_t hlen,
                             const uint8_t *needle, size_t nlen, size_t start);

/* Convenience wrappers (isize result, -1 when absent). */
ptrdiff_t zrt_find(zstr hay, zstr needle);
ptrdiff_t zrt_find_from(zstr hay, zstr needle, size_t start);

/* ------------------------------------------------------------------------- */
/* dyn / vtable ABI (RFC-0006 §C)                                            */
/* ------------------------------------------------------------------------- */

/* Version of the `dyn Interface` vtable layout. Bump whenever slot order or
 * slot signatures change (RFC-0006: layout is versioned, never reordered). */
#define Z_VT_VERSION 1u

/* ------------------------------------------------------------------------- */
/* Error-code registry (generated code registers Program.error_names)        */
/* ------------------------------------------------------------------------- */

typedef struct zrt_error_entry {
    uint32_t code;
    const char *name;
} zrt_error_entry;

/* Copy the entry array into a fixed-size internal table (max 512 entries). */
void zrt_register_errors(const zrt_error_entry *entries, size_t n);
const char *zrt_error_name(uint32_t code); /* "unknown error" if absent */
uint32_t zrt_error_code(const char *name); /* 0 (ok) if absent             */

/* Reserved error code for allocation failure, distinct from user errors so
 * the checker's 1..N interning can never collide with it. */
#define ZRT_ERR_OUT_OF_MEMORY ((uint32_t)0xFFFF0001u)

/* Reserved runtime error codes for structured concurrency (RFC-0009). They sit
 * in the same high range as ZRT_ERR_OUT_OF_MEMORY so the checker's small
 * interned user codes (1..N) can never collide with them. zrt_error_name()
 * renders them as "cancelled" / "ThreadLimit" / "SpawnFailed". */
#define ZRT_ERR_CANCELLED ((uint32_t)0xFFFF0002u)
#define ZRT_ERR_THREAD_LIMIT ((uint32_t)0xFFFF0003u)
#define ZRT_ERR_SPAWN_FAILED ((uint32_t)0xFFFF0004u)

/* Reserved error codes for bounded channels (RFC-0010, M2-9b), same high range
 * as the other runtime codes. zrt_error_name() renders them as
 * "ChannelClosed" / "WouldBlock" / "ChannelInvalid". */
#define ZRT_ERR_CHAN_CLOSED ((uint32_t)0xFFFF0005u)
#define ZRT_ERR_WOULD_BLOCK ((uint32_t)0xFFFF0006u)
#define ZRT_ERR_CHAN_INVALID ((uint32_t)0xFFFF0007u)

/* Reserved error codes for the HTTP/1.1 server (RFC-0011, M2-10). */
#define ZRT_ERR_HTTP_INVALID ((uint32_t)0xFFFF0008u) /* bad handle/argument      */
#define ZRT_ERR_HTTP_ADDR ((uint32_t)0xFFFF0009u)    /* bad host:port / bind      */
#define ZRT_ERR_HTTP_START ((uint32_t)0xFFFF000Au)   /* run() already running     */
#define ZRT_ERR_HTTP_STOPPED ((uint32_t)0xFFFF000Bu) /* server already stopped    */
#define ZRT_ERR_HTTP_BACKPRESSURE ((uint32_t)0xFFFF000Cu) /* stream write over limit */

/* File-I/O result codes (RFC-0014, M2-13). The zrt_file_* functions return
 * `int64_t`: >= 0 is a byte count/size, a negative value is one of these codes.
 * They are int32_t (not the reserved 0xFFFFxxxx range) because they travel in
 * int64_t and are compared directly by std.fs. */
#define ZRT_ERR_FILE_NOTFOUND ((int32_t)-4001)
#define ZRT_ERR_FILE_DENIED ((int32_t)-4002)
#define ZRT_ERR_FILE_IO ((int32_t)-4003)
#define ZRT_ERR_FILE_TOOBIG ((int32_t)-4004)
#define ZRT_ERR_FILE_INVALID ((int32_t)-4005)
/* Whole-file API limit (defensive: prevents OOM by a huge/untrusted file). */
#define ZRT_FILE_MAX_BYTES ((int64_t)(16 * 1024 * 1024))

/* TCP client result codes (M2-21). Like the file codes they are plain negative
 * int32_t values carried in int64_t so std.net comparisons are direct. */
#define ZRT_ERR_NET_RESOLVE ((int32_t)-4006) /* getaddrinfo / invalid host name  */
#define ZRT_ERR_NET_CONNECT ((int32_t)-4007) /* refused / unreachable / timeout  */
#define ZRT_ERR_NET_IO ((int32_t)-4008)      /* send/recv/close/socket I/O error */
#define ZRT_ERR_NET_INVALID ((int32_t)-4009) /* bad fd/argument                  */
#define ZRT_ERR_NET_LISTEN ((int32_t)-4014)  /* bind/listen failed               */
#define ZRT_ERR_NET_TIMEOUT ((int32_t)-4015) /* accept deadline expired          */

/* Cryptographic randomness result codes (M3-1, §18.2/§14.1). */
#define ZRT_ERR_RAND_IO ((int32_t)-4016)      /* no OS entropy source available   */
#define ZRT_ERR_RAND_INVALID ((int32_t)-4017) /* NULL buffer with len > 0         */

/* WebSocket server result codes (RFC 6455, §15.2, M2-24). */
#define ZRT_ERR_WS_PROTOCOL ((int32_t)-4010) /* bad frame/handshake               */
#define ZRT_ERR_WS_TOOBIG ((int32_t)-4011)   /* payload > 1 MiB or > buffer       */
#define ZRT_ERR_WS_IO ((int32_t)-4012)       /* socket I/O error / timeout        */
#define ZRT_ERR_WS_CLOSED ((int32_t)-4013)   /* close frame or peer EOF           */

/* ------------------------------------------------------------------------- */
/* Structured concurrency (RFC-0009, M2-9a) — POSIX threads carrier          */
/*                                                                           */
/* OWNER: runtime teammate (M2-9a). v1 semantics; the §10.2 async runtime    */
/* replaces the thread-per-task carrier in M3, without changing these APIs.  */
/*                                                                           */
/*   scope { ... }                                                           */
/*     - zrt_scope_enter() pushes a scope onto the calling thread's TLS       */
/*       stack (nesting supported; one stack per thread).                     */
/*     - zrt_scope_leave() joins every non-detached task spawned into that    */
/*       scope, pops it from the TLS stack, and returns the first child      */
/*       error code (0 = ok). It is idempotent: repeating the call before     */
/*       the next zrt_scope_enter() on the same thread returns the same      */
/*       error code.                                                         */
/*     - zrt_scope_cancel() sets the cancel flag. Cancellation is            */
/*       COOPERATIVE (no pthread_cancel): tasks must poll                     */
/*       zrt_check_cancelled().                                              */
/*                                                                           */
/*   spawn / detach                                                          */
/*     - One OS thread per spawn/detach. A fixed 1 MiB stack per task.       */
/*     - args are copied into a runtime-owned heap block (spawn does not     */
/*       promise zero allocation; error paths allocate nothing). The block   */
/*       is released by the runtime after the task returns.                  */
/*     - The task entry point returns void*; its low 32 bits are the Z error  */
/*       code of a fallible fn (0 = ok).                                     */
/*     - A non-cancelled child error cancels the scope and is recorded as the */
/*       scope's first error (only the first is kept). A task returning the   */
/*       cancellation code is considered cancelled, not failed: it neither    */
/*       cancels the scope nor is propagated by zrt_scope_leave().           */
/*     - zrt_detach_spawn() creates a detached thread: it belongs to no scope,*/
/*       is never joined, and its error code is ignored (checker E0712       */
/*       guarantees the target is non-fallible and returns void).            */
/*                                                                           */
/*   thread limit                                                            */
/*     - At most ZRT_MAX_THREADS (256 by default) live runtime-managed        */
/*       threads (spawn + detach). Exceeding the limit makes the spawn call   */
/*       return ZRT_ERR_THREAD_LIMIT without creating a thread (no panic, no  */
/*       silent fallback). pthread_create()/allocation failures return        */
/*       ZRT_ERR_SPAWN_FAILED.                                               */
/*                                                                           */
/*   cancellation code                                                       */
/*     - zrt_check_cancelled() returns 0 when no enclosing scope (walking the */
/*       whole TLS stack) is cancelled, otherwise the cancellation error code:*/
/*       the program's registered "cancelled" code when generated code        */
/*       registered one, else ZRT_ERR_CANCELLED.                             */
/*                                                                           */
/* Z `extern fn` mapping: the scalar typedefs below and the non-const pointer */
/* parameters exist so a Z declaration such as                             */
/*   extern fn zrt_atomic_i32_add(p: &mut i32, d: i32) -> i32;               */
/* produces a C prototype identical to this header. Do not add const here.    */
/* ------------------------------------------------------------------------- */

typedef struct zrt_scope zrt_scope; /* opaque; created by zrt_scope_enter() */

/* Push a new scope onto the current thread's TLS scope stack. Aborts via a
 * zero-allocation panic if the runtime cannot allocate the scope. */
zrt_scope *zrt_scope_enter(void);

/* Join all spawned tasks of `scope`, pop it from the TLS stack, release the
 * runtime resources and return the first recorded child error code (0 = ok).
 * NULL is accepted and returns 0. Idempotent while the struct is still valid
 * (i.e. until the next zrt_scope_enter() on the same thread). */
int zrt_scope_leave(zrt_scope *scope);

/* Set the cooperative cancel flag (children observe it at cancellation
 * points). NULL is a no-op. */
void zrt_scope_cancel(zrt_scope *scope);

/* Cancellation point: 0 if no enclosing scope is cancelled, otherwise the
 * cancellation error code (see ZRT_ERR_CANCELLED above). */
int zrt_check_cancelled(void);

/* Copy `args_size` bytes of `args` into a runtime heap block and start `fn`
 * on a new OS thread as a child of `scope`. Returns 0 on success,
 * ZRT_ERR_THREAD_LIMIT when the live-thread limit would be exceeded, or
 * ZRT_ERR_SPAWN_FAILED on allocation/thread-creation failure.
 *
 * The non-zero returns are the reserved 32-bit error-code bit patterns above
 * (clang/GCC preserve them through `int`); compare them as uint32_t. Generated
 * C propagates them through the surrounding error union (`!void` = uint32_t). */
int zrt_spawn(zrt_scope *scope, void *(*fn)(void *), void *args, size_t args_size);

/* Same as zrt_spawn() but detached: the task is not owned by any scope, is
 * never joined, and its return value (error code) is discarded. */
int zrt_detach_spawn(void *(*fn)(void *), void *args, size_t args_size);

/* Maximum live runtime-managed threads (compile-time override). */
#ifndef ZRT_MAX_THREADS
#define ZRT_MAX_THREADS 256
#endif

/* Stack size reserved per spawned/detached task (compile-time override). */
#ifndef ZRT_THREAD_STACK
#define ZRT_THREAD_STACK (1024u * 1024u)
#endif

/* Current limit (== ZRT_MAX_THREADS) and live runtime-managed thread count. */
size_t zrt_thread_limit(void);
int zrt_thread_count(void);

/* Runtime-assigned thread id: unique among live threads. The main thread gets
 * one lazily on its first call; spawned threads get theirs at spawn time.
 * Opaque numeric value; only equality is meaningful. */
uint64_t zrt_thread_id(void);

/* ------------------------------------------------------------------------- */
/* Atomics (RFC-0009 §运行时 API) — all operations are SeqCst                */
/* ------------------------------------------------------------------------- */
/* Implemented with the compiler __atomic builtins (GCC/Clang). The scalar
 * typedefs (instead of structs) keep the C prototypes identical to the ones
 * generated for Z `extern fn` declarations. SeqCst is the M2-9a default;
 * explicitly-ordered variants are M3 work (§10.3). */

typedef int32_t zrt_atomic_i32;
typedef int64_t zrt_atomic_i64;
typedef bool zrt_atomic_bool;

/* new() returns the initial value; load/store/xchg/cas follow C11 atomics.
 * add()/sub() return the OLD value (RFC-0009). */
zrt_atomic_i32 zrt_atomic_i32_new(int32_t value);
int32_t zrt_atomic_i32_add(zrt_atomic_i32 *a, int32_t value); /* returns old */
int32_t zrt_atomic_i32_sub(zrt_atomic_i32 *a, int32_t value); /* returns old */
int32_t zrt_atomic_i32_load(zrt_atomic_i32 *a);
void zrt_atomic_i32_store(zrt_atomic_i32 *a, int32_t value);
int32_t zrt_atomic_i32_xchg(zrt_atomic_i32 *a, int32_t value); /* returns old */
bool zrt_atomic_i32_cas(zrt_atomic_i32 *a, int32_t expected, int32_t desired);

zrt_atomic_i64 zrt_atomic_i64_new(int64_t value);
int64_t zrt_atomic_i64_add(zrt_atomic_i64 *a, int64_t value); /* returns old */
int64_t zrt_atomic_i64_sub(zrt_atomic_i64 *a, int64_t value); /* returns old */
int64_t zrt_atomic_i64_load(zrt_atomic_i64 *a);
void zrt_atomic_i64_store(zrt_atomic_i64 *a, int64_t value);
int64_t zrt_atomic_i64_xchg(zrt_atomic_i64 *a, int64_t value); /* returns old */
bool zrt_atomic_i64_cas(zrt_atomic_i64 *a, int64_t expected, int64_t desired);

/* Bool atomics: load/store/xchg/cas are the primary operations. add() is
 * logical set-if-value (fetch-or) and sub() logical clear-if-value
 * (fetch-and-not); both return the old value. Integer counters belong in
 * zrt_atomic_i32/i64. */
zrt_atomic_bool zrt_atomic_bool_new(bool value);
zrt_atomic_bool zrt_atomic_bool_add(zrt_atomic_bool *a, bool value); /* old */
zrt_atomic_bool zrt_atomic_bool_sub(zrt_atomic_bool *a, bool value); /* old */
bool zrt_atomic_bool_load(zrt_atomic_bool *a);
void zrt_atomic_bool_store(zrt_atomic_bool *a, bool value);
bool zrt_atomic_bool_xchg(zrt_atomic_bool *a, bool value); /* returns old */
bool zrt_atomic_bool_cas(zrt_atomic_bool *a, bool expected, bool desired);

/* ------------------------------------------------------------------------- */
/* Mutex / Condvar (RFC-0009) — integer opaque handles                       */
/* ------------------------------------------------------------------------- */
/* 0 is never a valid handle: zrt_mutex_new()/zrt_condvar_new() return 0 on
 * allocation failure and passing 0 to the other functions panics with a
 * static (zero-allocation) message. destroy() must not race with use.
 * Mutexes are non-recursive; condvar waits may wake spuriously, so callers
 * re-check their predicate in a loop. type: zrt_mutex_handle maps to Z u64. */

typedef uint64_t zrt_mutex_handle;
typedef uint64_t zrt_condvar_handle;

zrt_mutex_handle zrt_mutex_new(void);   /* create + init; 0 on failure */
zrt_mutex_handle zrt_mutex_init(void);  /* alias of zrt_mutex_new() */
void zrt_mutex_destroy(zrt_mutex_handle handle);
void zrt_mutex_lock(zrt_mutex_handle handle);
bool zrt_mutex_try_lock(zrt_mutex_handle handle); /* true when acquired */
void zrt_mutex_unlock(zrt_mutex_handle handle);

zrt_condvar_handle zrt_condvar_new(void);  /* create + init; 0 on failure */
zrt_condvar_handle zrt_condvar_init(void); /* alias of zrt_condvar_new() */
void zrt_condvar_destroy(zrt_condvar_handle handle);
/* Must be called while holding the associated mutex; returns with it held. */
void zrt_condvar_wait(zrt_condvar_handle cond, zrt_mutex_handle mutex);
void zrt_condvar_signal(zrt_condvar_handle handle);
void zrt_condvar_broadcast(zrt_condvar_handle handle);

/* ------------------------------------------------------------------------- */
/* Bounded channels + monotonic time (RFC-0010, M2-9b)                       */
/* ------------------------------------------------------------------------- */
/* A channel is a bounded FIFO ring of raw byte elements:
 *   - zrt_chan_new(elem_size, cap) returns an integer handle (0 = failure or
 *     invalid arguments: elem_size >= 1 and cap in 1..ZRT_CHAN_MAX_CAP).
 *   - send() copies elem_size bytes into the ring and blocks while the ring is
 *     full (backpressure: a fast producer is slowed down by the consumer);
 *     recv() copies the oldest element out and blocks while the ring is empty.
 *   - try_send()/try_recv() never block: full/empty returns
 *     ZRT_ERR_WOULD_BLOCK (so overloads can be counted, §10.4).
 *   - close() is idempotent and wakes every waiter (broadcast on not_empty and
 *     not_full). After close: send()/try_send() return ZRT_ERR_CHAN_CLOSED;
 *     recv()/try_recv() keep draining the buffered elements first and return
 *     ZRT_ERR_CHAN_CLOSED only once the ring is empty (§10.1.3.2).
 *   - Handles are integer opaque values so std.channel can keep them in a Z
 *     u64 field. Handle 0 is invalid: the element operations return
 *     ZRT_ERR_CHAN_INVALID; free()/close() are no-ops. A non-zero handle must
 *     come from zrt_chan_new().
 *   - The element buffers are typed `uint8_t *` (not `void *`, not const) so
 *     the C prototypes are byte-identical to the ones codegen emits for a Z
 *     `extern fn ... (p: *mut u8)`; Z callers cast their `*mut T` buffer.
 *
 * Blocking waits use 10 ms timed slices (ZRT_CHAN_CANCEL_SLICE_NS) and poll
 * zrt_check_cancelled(): a blocked send/recv/select2 inside a cancelled scope
 * returns the cancellation error code within ~10 ms (plus scheduler latency).
 * The runtime never drops an element because of cancellation: an operation
 * that can complete immediately completes first, and cancellation is only
 * observed when the operation would block.
 *
 * zrt_chan_free() destroys the channel; the caller must guarantee that no
 * other thread is using or blocked on the handle (single-owner teardown).
 * The runtime never runs element destructors: heap-owning elements are the
 * caller's responsibility (M3 adds an owned message type, §10.1.3).
 */
#ifndef ZRT_CHAN_MAX_CAP
#define ZRT_CHAN_MAX_CAP ((size_t)1u << 20) /* 1,048,576 elements */
#endif
#ifndef ZRT_CHAN_CANCEL_SLICE_NS
#define ZRT_CHAN_CANCEL_SLICE_NS 10000000ull /* 10 ms */
#endif

uint64_t zrt_chan_new(size_t elem_size, size_t cap); /* 0 = failure/invalid */
void zrt_chan_free(uint64_t chan);
int zrt_chan_send(uint64_t chan, uint8_t *elem);     /* 0; CLOSED/CANCELLED  */
int zrt_chan_recv(uint64_t chan, uint8_t *out);      /* 0; CLOSED when drained */
int zrt_chan_try_send(uint64_t chan, uint8_t *elem); /* 0; WOULD_BLOCK/CLOSED */
int zrt_chan_try_recv(uint64_t chan, uint8_t *out);  /* 0; WOULD_BLOCK/CLOSED */
void zrt_chan_close(uint64_t chan);
size_t zrt_chan_len(uint64_t chan);      /* buffered elements; 0 if invalid */
size_t zrt_chan_capacity(uint64_t chan); /* configured cap; 0 if invalid */
/* Wait until a or b is readable, a has priority. Returns 0 for a, 1 for b, or
 * an error code (ZRT_ERR_CHAN_INVALID / ZRT_ERR_CHAN_CLOSED / cancellation).
 * Readiness order: a has buffered data -> 0; else b has data -> 1; else a is
 * closed+drained -> CLOSED; else b is closed+drained -> CLOSED; else wait in
 * 10 ms slices (a send/close on a wakes immediately, b is re-checked each
 * slice). Data wins over closed: a closed+drained with data in b returns 1.
 * select2 never consumes an element: the caller recv()s the selected channel. */
int zrt_chan_select2(uint64_t a, uint64_t b);

/* Time + randomness helpers (timeouts, rate limiting, diagnostics, M2-11). */
uint64_t zrt_now_ns(void);      /* CLOCK_MONOTONIC ns; never goes backwards */
void zrt_sleep_ns(uint64_t ns); /* relative sleep, EINTR-safe */

/* Wall-clock (UNIX epoch) nanoseconds from CLOCK_REALTIME (RFC-0012).
 * NOT strictly monotonic: NTP/manual clock steps can move it backwards, so use
 * zrt_now_ns() for durations and this only for calendar timestamps/log lines.
 * Falls back to CLOCK_MONOTONIC + a one-time (wall - monotonic) offset when
 * CLOCK_REALTIME is unavailable; returns 0 when both clocks fail. */
uint64_t zrt_wall_clock_ns(void);

/* NON-CRYPTOGRAPHIC process-level PRNG (xorshift64*; RFC-0012) for sampling,
 * request jitter, shuffling and tests (std.rand). Thread-safe without locks:
 * each thread owns a TLS xorshift64* state seeded lazily from a process seed
 * mixed from wall clock, pid, a global call counter and the TLS address.
 * **NOT suitable for tokens, keys, nonces, salts or anything security
 * related** — use zrt_random_bytes() for those. Not fork-safe: a child
 * process inherits the parent's seed (reseed in the child if independent
 * streams matter). */
uint64_t zrt_random_u64(void);

/* CRYPTOGRAPHICALLY SECURE random bytes (M3-1, §18.2/§14.1) for tokens, keys,
 * nonces, salts and session ids (std.crypto). Source: the Linux `getrandom(2)`
 * syscall (raw syscall; works in static musl builds), with a fallback to
 * reading a non-blocking /dev/urandom loop when getrandom is unavailable or
 * fails (e.g. ENOSYS). EINTR is retried and short reads are looped.
 *   - returns 0 on success;
 *   - ZRT_ERR_RAND_INVALID (-4017) when buf == NULL and len > 0;
 *   - ZRT_ERR_RAND_IO (-4016) when no OS entropy source is usable.
 * len == 0 is a successful no-op (buf may be NULL). There is no user-space
 * DRBG layer (the OS CSPRNG is used directly); Windows BCrypt is M3 work.
 * Blocks until the OS has entropy (getrandom without GRND_NONBLOCK). */
int32_t zrt_random_bytes(uint8_t *buf, size_t len);

/* Process-wide static pointer slots (RFC-0012, M2-11) — std.log/std.metrics use
 * them for process singletons because Z has no top-level mutable globals.
 * Slots 0..15 are reserved for std; ids outside 0..ZRT_STATIC_SLOT_COUNT-1 are
 * ignored (get returns 0, set returns 0). Values are opaque uintptr_t bit
 * patterns (Z u64), typically @alloc'd structs: the runtime never dereferences
 * or frees them, and they live for the process lifetime (the caller owns the
 * pointee; a singleton's allocation is intentionally never freed).
 * Access is atomic (SeqCst), so a lock-free singleton init pattern works:
 *   prev = zrt_static_slot_set(slot, new_ptr);
 *   if (prev != 0) { free(new_ptr); use(prev); } else { use(new_ptr); }
 * set() returns the previous value (0 when the slot was empty). */
#define ZRT_STATIC_SLOT_COUNT 16
uint64_t zrt_static_slot_get(int32_t slot);
uint64_t zrt_static_slot_set(int32_t slot, uint64_t value);

/* ------------------------------------------------------------------------- */
/* HTTP/1.1 server (RFC-0011, M2-10)                                         */
/* ------------------------------------------------------------------------- */
/* OWNER: runtime teammate (M2-10). Bounded worker-pool server (NOT one thread
 * per connection, §10.2):
 *   - one accept loop (the thread calling zrt_http_server_run) polls the
 *     listening socket with a 100 ms timeout and checks the stop flag, the
 *     SIGINT/SIGTERM flag (installed once, before the first run) and the TLS
 *     scope cancellation flag;
 *   - `workers` worker threads (clamped to 1..64, 0 = default 4) take accepted
 *     connections from a bounded queue (queue_cap clamped to 1..4096,
 *     0 = default 64). A connection arriving while the queue is full gets a
 *     minimal `503 Service Unavailable` and is closed (backpressure, §10.4);
 *   - each connection is served synchronously with a 5 s receive timeout
 *     (SO_RCVTIMEO): HTTP/1.1 request line/header parsing, Content-Length or
 *     chunked request bodies, keep-alive (HTTP/1.1 default unless
 *     Connection: close; HTTP/1.0 only with Connection: keep-alive), at most
 *     100 requests per connection.
 *
 * Limits: request line 8 KiB, single header 8 KiB, headers 32 KiB total and at
 * most 100, body 1 MiB. Violations answer 431 (line/headers), 413 (body), 400
 * (malformed) or 408 (receive timeout mid-request) and close the connection;
 * every such error bumps the error counter.
 *
 * Responses: status line + headers + body with automatic `Date` and `Server`
 * headers. The runtime always knows the body length and emits
 * `Content-Length` by default; if the handler sets
 * `Transfer-Encoding: chunked`, HTTP/1.1 responses use chunked framing and
 * HTTP/1.0 falls back to close-delimited framing. HEAD responses keep the
 * headers (including Content-Length) but never send a body.
 *
 * Handler contract: `handler(req, res, user)`, where req/res are opaque
 * handles for the accessors/setters below. Return 0 after setting the
 * response; a non-zero return makes the runtime discard the response and send
 * `500` (and bumps the error counter).
 *
 * zrt_http_server_run() blocks. It returns 0 after a graceful stop
 * (zrt_http_server_stop(), SIGINT/SIGTERM) or ZRT_ERR_CANCELLED when the
 * calling thread's scope is cancelled (after the same graceful stop).
 * ZRT_ERR_HTTP_INVALID / _START / _STOPPED report bad handles or lifecycle
 * misuse.
 *
 * Z `extern fn` interoperability (see std/http.z): strings cross the ABI as
 * `zstr` by value (Z `str`), pointers are never const (Z has no `*const T`),
 * and out-parameters are primitives or `zstr *` (Z `*mut str`).
 * zrt_http_server_bound_addr() returns a runtime-owned zstr valid until
 * zrt_http_server_free(); zrt_http_server_bound_port() returns the actual
 * port (needed when the address asked for port 0).
 */

typedef int (*zrt_http_handler)(uint64_t req, uint64_t res, uint8_t *user);

/* Create + bind + listen. `addr` is "host:port" (port may be 0). Returns 0
 * when the address is invalid or bind/listen fails.
 *
 * M3-3 environment overrides (read here; precedence env > argument > default):
 *   - ZRT_HTTP_WORKERS    handler worker threads (argument `workers`, default 4,
 *                         clamped to 1..64);
 *   - ZRT_HTTP_MAX_CONNS  live-connection limit of the epoll reactor
 *                         (default 65536, clamped 1..1048576; extra accepted
 *                         connections get 503). M3-13 raised the default from
 *                         4096 so 10k simultaneously-live connections work out
 *                         of the box; the listen backlog is 8192 (kernel caps
 *                         it at net.core.somaxconn) and the bounded request
 *                         queue maps to queue_cap*8 clamped 512..16384 so a 10k
 *                         request burst can be queued without 503;
 *   - ZRT_HTTP_IDLE_MS    idle keep-alive timeout in milliseconds (default
 *                         5000, clamped to 100..600000);
 *   - ZRT_HTTP_REACTORS   number of epoll reactor threads (1..8, default 1,
 *                         clamped). All reactors share one non-blocking
 *                         listener (level-triggered accept, thundering-herd
 *                         wake-ups are harmless on loopback), one bounded
 *                         request queue and one worker pool; each reactor owns
 *                         its epoll set and connections. N>1 requires the
 *                         epoll path (ignored by ZRT_HTTP_LEGACY).
 * Invalid/empty values are ignored. The reactor also bounds per-connection
 * pending response bytes to 8 MiB (ZRT_HTTP_PENDING_MAX); waiting responses
 * are drained with EPOLLOUT so slow clients no longer occupy a worker. */
uint64_t zrt_http_server_new(zstr addr, size_t workers, size_t queue_cap);
/* Blocking serve loop; see the handler contract above. */
int zrt_http_server_run(uint64_t srv, zrt_http_handler handler, uint8_t *user);
/* Idempotent graceful stop: stop accepting, let workers finish the queued
 * connections, then unblock run(). Safe from another thread or a signal
 * handler (only sets atomics and broadcasts). */
int zrt_http_server_stop(uint64_t srv);
/* Actual "host:port" (runtime-owned buffer, valid until server_free) or
 * {NULL, 0}; actual port number or -1. */
zstr zrt_http_server_bound_addr(uint64_t srv);
int zrt_http_server_bound_port(uint64_t srv);
/* Must be called after run() returned; no other thread may use the server. */
void zrt_http_server_free(uint64_t srv);
/* Observability counters (atomic; monotonic except live_conns). */
uint64_t zrt_http_server_requests(uint64_t srv); /* parsed+queued requests      */
uint64_t zrt_http_server_errors(uint64_t srv);   /* error responses / overflows */
/* M3-5 stats extension (multi-reactor aware; all advisory snapshots). */
uint64_t zrt_http_server_accepted(uint64_t srv);      /* accepted connections    */
uint64_t zrt_http_server_closed(uint64_t srv);        /* closed connections      */
uint64_t zrt_http_server_live_conns(uint64_t srv);    /* currently live conns    */
uint64_t zrt_http_server_reactor_count(uint64_t srv); /* effective reactors     */
uint64_t zrt_http_server_queue_rejects(uint64_t srv); /* 503: request queue full */

/* Request accessors: returned zstr points into per-request storage valid until
 * the handler returns. Invalid handles yield {NULL, 0}. */
zstr zrt_http_req_method(uint64_t req);
zstr zrt_http_req_path(uint64_t req);  /* path only, without "?query" */
zstr zrt_http_req_query(uint64_t req); /* bytes after '?', no %-decoding */
/* 11 = HTTP/1.1, 10 = HTTP/1.0, 0 = invalid handle. */
int zrt_http_req_version(uint64_t req);
/* Case-insensitive header lookup: 0 = found (*out written), 1 = not found,
 * -1 = invalid handle/out. First matching header wins. */
int zrt_http_req_header(uint64_t req, zstr name, zstr *out);
/* Decoded request body bytes (may contain NUL); valid until handler returns. */
zstr zrt_http_req_body(uint64_t req);
/* Extra []u8 accessor: body pointer (NULL when empty) + length. */
uint8_t *zrt_http_req_body_ptr(uint64_t req, size_t *len);
/* Per-request user-context slot (uintptr_t, 0 = none). std.Router uses it to
 * carry match parameters; the runtime never interprets or frees it, and it is
 * reset to 0 for every request. */
uint64_t zrt_http_req_ctx(uint64_t req);
void zrt_http_req_set_ctx(uint64_t req, uint64_t ctx);

/* Response setters (0 = ok). Names/values and body are copied into
 * runtime-owned storage; repeated calls replace status/body and append
 * headers. */
int zrt_http_res_status(uint64_t res, int32_t code);
int zrt_http_res_header(uint64_t res, zstr key, zstr value);
int zrt_http_res_body(uint64_t res, zstr body);
/* Extra []u8 accessor: copy `len` raw bytes into the response body. */
int zrt_http_res_body_ptr(uint64_t res, uint8_t *body, size_t len);

/* Minimal streaming response API (M3-3, §15.2.5; stdlib wraps it later).
 *
 * NOTE: this is a bounded *accumulating* implementation, not true chunked
 * streaming (documented M3-3 simplification): the response body is accumulated
 * in memory (ZRT_HTTP_STREAM_MAX_BYTES = 1 MiB) and then written by the normal
 * response path with Content-Length. `stream_write` never blocks; when the
 * accumulated body would exceed 1 MiB it returns ZRT_ERR_HTTP_BACKPRESSURE
 * (0xFFFF000C) and appends nothing. The regular response setters remain
 * unchanged; stream_begin replaces status/body and sets Content-Type.
 *
 *   begin: 0 | ZRT_ERR_HTTP_INVALID (bad handle/status)
 *   write: 0 | ZRT_ERR_HTTP_INVALID | ZRT_ERR_HTTP_BACKPRESSURE (limit)
 *   end:   0 | ZRT_ERR_HTTP_INVALID (not streaming)
 */
#define ZRT_HTTP_STREAM_MAX_BYTES ((size_t)1024u * 1024u)
int32_t zrt_http_res_stream_begin(uint64_t res, int32_t status, zstr content_type);
int32_t zrt_http_res_stream_write(uint64_t res, zstr data);
int32_t zrt_http_res_stream_end(uint64_t res);



/* ------------------------------------------------------------------------- */
/* Process arguments, environment, exit + small file I/O (RFC-0014, M2-13)   */
/* ------------------------------------------------------------------------- */
/* argv capture for std.process.args(): codegen calls zrt_set_args(argc, argv)
 * once at the start of `main`, before any Z code. The argv pointer array is
 * NOT copied and must stay valid for the process lifetime (it points at the
 * real process argv), so this function is not thread-safe: call it before any
 * threads exist. Afterwards all accessors are read-only and thread-safe. */
void zrt_set_args(int argc, char **argv);
size_t zrt_argc(void);        /* captured argc (0 if zrt_set_args not called) */
zstr zrt_arg(size_t i);       /* i >= argc (or NULL entry) -> {NULL, 0}        */

/* getenv(name): non-owning view into the process environment (valid for the
 * process lifetime; the runtime never copies or frees it). Name is copied into
 * a 256-byte stack buffer internally (longer/invalid names -> empty result).
 * Returns {NULL, 0} when the variable is absent. Environment is treated as
 * read-only (no setenv in M2). */
zstr zrt_env(zstr name);

/* Exit with `code` (noreturn). Uses C exit(): stdio is flushed, but no Z
 * cleanup runs (M2 has no implicit Drop/global destructors; §4.2.5). */
void zrt_exit(int32_t code) __attribute__((noreturn));

/* Small whole-file I/O API (no directory traversal/streaming; §14 M2 limits).
 * Paths are zstr views; the runtime copies them into a stack buffer. Single
 * file limit: ZRT_FILE_MAX_BYTES (16 MiB, defensive).
 *   zrt_file_read(path, buf, cap): returns bytes read (>= 0). The file is
 *     completely readable only when its size is <= cap; otherwise (and when
 *     the file exceeds ZRT_FILE_MAX_BYTES) returns ZRT_ERR_FILE_TOOBIG without
 *     writing a partial buffer.
 *   zrt_file_write(path, buf, len): truncates/creates the file, writes exactly
 *     len bytes, returns len (or a negative error code; len > 16 MiB -> TOOBIG).
 *   zrt_file_size(path): file size in bytes (>= 0) or a negative error code.
 *   zrt_file_exists(path): 1 = exists, 0 = not found/any error. */
int64_t zrt_file_read(zstr path, uint8_t *buf, size_t cap);
int64_t zrt_file_write(zstr path, uint8_t *buf, size_t len);
int64_t zrt_file_size(zstr path);
int32_t zrt_file_exists(zstr path);

/* ------------------------------------------------------------------------- */
/* TCP client (M2-21) — minimal blocking TCP for std.net / HTTP client / OTLP */
/* ------------------------------------------------------------------------- */
/* Blocking client TCP with DNS via getaddrinfo() (AF_UNSPEC, SOCK_STREAM; no
 * DNS cache, no TLS). Handles are raw int64 fds (>= 0); negative values are
 * ZRT_ERR_NET_* codes.
 *
 * zrt_net_connect(host, port):
 *   - host is a zstr: an IPv4/IPv6 literal or a hostname resolved by
 *     getaddrinfo() (musl-static compatible). Empty/oversized/NUL-containing
 *     names and getaddrinfo failures -> ZRT_ERR_NET_RESOLVE.
 *   - port 0 -> ZRT_ERR_NET_INVALID; connection refused/unreachable or the
 *     5 s connect deadline (non-blocking connect + poll, ZRT_NET_CONNECT_MS)
 *     -> ZRT_ERR_NET_CONNECT; socket creation failures -> ZRT_ERR_NET_IO.
 *   - On success the fd is in blocking mode with SO_RCVTIMEO/SO_SNDTIMEO =
 *     ZRT_NET_DEFAULT_MS (5 s) and TCP_NODELAY set (small HTTP/OTLP requests).
 *   - DNS resolution itself is bounded by the system resolver, not by this
 *     timeout (documented limitation).
 *
 * zrt_net_send(fd, buf, len): blocking send-all; returns len or a negative
 *   ZRT_ERR_NET_* code (EINTR retried, MSG_NOSIGNAL: no SIGPIPE).
 * zrt_net_recv(fd, buf, cap): one blocking recv; returns bytes (0 = EOF) or a
 *   negative error code (SO_RCVTIMEO expiry -> ZRT_ERR_NET_IO). Callers loop
 *   until 0/error for a whole message.
 * zrt_net_close(fd): close(2); 0 or ZRT_ERR_NET_INVALID/_IO. The caller must
 *   not use the handle afterwards (raw fd, single close; no registry).
 * zrt_net_set_timeout(fd, ms): set SO_RCVTIMEO + SO_SNDTIMEO; ms > 0 is the
 *   timeout in milliseconds, ms == 0 disables it (blocking), negative ->
 *   ZRT_ERR_NET_INVALID.
 */
#define ZRT_NET_CONNECT_MS 5000
#define ZRT_NET_DEFAULT_MS 5000

int64_t zrt_net_connect(zstr host, uint16_t port);
int64_t zrt_net_send(int64_t fd, uint8_t *buf, size_t len);
int64_t zrt_net_recv(int64_t fd, uint8_t *buf, size_t cap);
int32_t zrt_net_close(int64_t fd);
int32_t zrt_net_set_timeout(int64_t fd, int32_t ms);

/* ------------------------------------------------------------------------- */
/* Generic TCP server (listen/accept, M2-26; FastCGI/custom protocols)        */
/* ------------------------------------------------------------------------- */
/* Blocking TCP listener for protocols that are not HTTP (std.fastcgi etc.).
 * Mirrors the zrt_net_* client API:
 *
 *   zrt_tcp_listen(host, port):
 *     getaddrinfo(AF_UNSPEC, SOCK_STREAM, AI_PASSIVE) + SO_REUSEADDR + bind +
 *     listen(128). host is a zstr: an IPv4/IPv6 literal or hostname; an EMPTY
 *     host means "all interfaces" (wildcard, like ":port"). port 0 asks the
 *     kernel for an ephemeral port (query it with zrt_tcp_listen_port).
 *     Returns the listen fd (>= 0) or a negative code:
 *       ZRT_ERR_NET_INVALID (-4009) empty/oversized/NUL host? (empty means
 *         wildcard, so invalid means oversized or embedded NUL),
 *       ZRT_ERR_NET_RESOLVE (-4006) getaddrinfo failure,
 *       ZRT_ERR_NET_LISTEN  (-4014) bind/listen failure (e.g. address in use),
 *       ZRT_ERR_NET_IO      (-4008) socket creation failure.
 *   zrt_tcp_accept(listen_fd):
 *     blocking accept with a 5 s deadline (poll in 100 ms slices). Returns a
 *     connection fd (>= 0) or ZRT_ERR_NET_TIMEOUT (-4015) after 5 s, or an
 *     error code (ZRT_ERR_NET_INVALID/_IO). The accepted fd has
 *     SO_RCVTIMEO/SO_SNDTIMEO = 5 s and TCP_NODELAY set. The accept loop also
 *     polls the calling thread's TLS scope cancellation flag and returns the
 *     cancellation code when cancelled (so an accept loop can be a `spawn`ed
 *     task in a scope); close the listener with zrt_tcp_listen_close.
 *   zrt_tcp_listen_close(listen_fd): close the listener (0 / INVALID / IO).
 *   zrt_tcp_listen_port(listen_fd): actual bound port (1..65535) or -1.
 *   zrt_net_close(conn_fd): close accepted connections (already available).
 */
#define ZRT_TCP_BACKLOG 128
#define ZRT_NET_ACCEPT_MS 5000

int64_t zrt_tcp_listen(zstr host, uint16_t port);
int64_t zrt_tcp_accept(int64_t listen_fd);
int32_t zrt_tcp_listen_close(int64_t listen_fd);
int32_t zrt_tcp_listen_port(int64_t listen_fd);

/* ------------------------------------------------------------------------- */
/* WebSocket server handshake + frames (RFC 6455, §15.2, M2-24)              */
/* ------------------------------------------------------------------------- */
/* Runtime side of a server WebSocket upgrade. Inside an HTTP handler:
 *
 *   zrt_http_res_upgrade_ws(res);       // mark upgrade (HTTP/1.1 + Sec-WebSocket-Key)
 *   fd = zrt_http_req_take_conn(req);   // writes the 101 + headers, returns fd
 *   ... zrt_ws_recv / zrt_ws_send loop ...
 *   zrt_ws_close(fd, 1000);             // close frame + close(fd)
 *
 * `take_conn` writes the 101 handshake response (status line + automatic
 * Upgrade/Connection/Sec-WebSocket-Accept headers unless the handler set them,
 * plus all handler response headers) and transfers fd ownership to the
 * handler: after the handler returns the HTTP worker will not write a normal
 * response, will not keep-alive and will not close the fd.
 *
 * zrt_ws_accept_key(key): base64(SHA-1(key + RFC 6455 GUID)), a self-contained
 * SHA-1 + base64 (no external deps). Returns a thread-local buffer (28 chars)
 * valid until the next call on the same thread; invalid key -> {NULL, 0}.
 *
 * Frame API (blocking; an upgraded fd keeps the HTTP connection timeouts:
 * SO_RCVTIMEO/SO_SNDTIMEO = 5 s and TCP_NODELAY):
 *   zrt_ws_send: server frames are unmasked with FIN set; opcodes 0/1/2/8/9/10;
 *     len <= ZRT_WS_MAX_PAYLOAD (1 MiB); returns len or a negative WS code.
 *   zrt_ws_recv: reads exactly one frame into buf. The client MUST mask (else
 *     PROTOCOL); RSV != 0, fragmented frames (FIN=0), continuation frames and
 *     unknown opcodes -> PROTOCOL; payload > 1 MiB or > cap -> TOOBIG (the
 *     frame is not consumed: the caller should close the connection). A close
 *     frame is echoed (best effort) and returns CLOSED; TCP EOF returns
 *     CLOSED; ping/pong are returned to the caller with opcode 9/10 and their
 *     payload (std answers pongs). Returns the payload length (>= 0) and
 *     stores the opcode in *opcode; negative values are WS error codes.
 *   zrt_ws_close: sends a 2-byte close frame with `code` and closes the fd
 *     (single-close; no further use of the handle). Returns 0 or WS_IO.
 */
#define ZRT_WS_MAX_PAYLOAD (1024u * 1024u)

zstr zrt_ws_accept_key(zstr key);
int32_t zrt_http_res_upgrade_ws(uint64_t res);
int64_t zrt_http_req_take_conn(uint64_t req);
int64_t zrt_ws_send(int64_t fd, int32_t opcode, uint8_t *payload, size_t len);
int64_t zrt_ws_recv(int64_t fd, uint8_t *buf, size_t cap, int32_t *opcode);
int32_t zrt_ws_close(int64_t fd, int32_t code);

/* ------------------------------------------------------------------------- */
/* Headless UI runtime (M3-31, docs/ui-runtime-contract.md §1)                */
/* ------------------------------------------------------------------------- */
/* Headless framebuffer + built-in 5x7 ASCII font + input event ring. No
 * windowing backend: present() only increments the frame counter and the
 * inject_* calls are the only event sources (tests / std.gui). X11/Windows
 * backends are M4 work.
 *
 * framebuffer: w*h u32 pixels, row-major, packed 0xAARRGGBB, initialised to
 * 0x00000000 (transparent black). open() validates 1 <= w,h <=
 * ZRT_UI_MAX_DIM (4096) and returns a handle, or 0 on failure;
 * zrt_ui_error() reports the last ZRT_ERR_UI_* code (TLS, 0 = ok).
 * All functions are no-ops / return 0 for handle 0 and after close; a closed
 * handle stays a no-op (slots are reused only after close).
 *
 * Events: 64-entry ring per UI handle; inject_* and poll are thread-safe
 * (per-UI mutex). kind: 1=key (a=key), 2=mouse (a=x,b=y,c=buttons),
 * 3=close (headless: no a/b/c/d). poll returns 1 with an event, 0 when none,
 * -1 when the UI is closed/invalid. `zrt_ui_close` (destroy) is not
 * thread-safe against concurrent use of the same handle.
 *
 * Text: built-in 5x7 ASCII bitmap, printable 32..126, non-ASCII bytes render
 * as '?', scale >= 1 (scale < 1 is a no-op), clipping at the framebuffer
 * edges; each glyph advances 6*scale pixels.
 *
 * Z binding: use zrt_ui_poll_raw(ui, *mut u8) with 5 x i32 [kind,a,b,c,d]
 * (the C zrt_ui_poll takes zrt_ui_event*, which Z cannot name); other calls
 * map directly; title/text use zstr (repo string ABI).
 */
#define ZRT_UI_MAX_DIM 4096
#define ZRT_UI_EVENT_QUEUE 64

typedef struct zrt_ui_event {
    int32_t kind; /* 0=none 1=key 2=mouse 3=close 4=resize(reserved) */
    int32_t a;
    int32_t b;
    int32_t c;
    int32_t d;
} zrt_ui_event;

#define ZRT_ERR_UI_OPEN ((int32_t)-4030)   /* open failed (registry/alloc)      */
#define ZRT_ERR_UI_SIZE ((int32_t)-4031)   /* invalid width/height/scale        */
#define ZRT_ERR_UI_HANDLE ((int32_t)-4032) /* invalid/closed ui handle         */
#define ZRT_ERR_UI_EVENT ((int32_t)-4033)  /* invalid event pointer/queue      */
#define ZRT_ERR_UI_IO ((int32_t)-4034)     /* headless backend failure          */
#define ZRT_ERR_UI_X11 ((int32_t)-4035)    /* X11 connect/setup/protocol failure */

uint64_t zrt_ui_open(int32_t w, int32_t h, zstr title);
void zrt_ui_close(uint64_t ui);
int32_t zrt_ui_width(uint64_t ui);
int32_t zrt_ui_height(uint64_t ui);
void zrt_ui_clear(uint64_t ui, uint32_t rgba);
void zrt_ui_fill_rect(uint64_t ui, int32_t x, int32_t y, int32_t w, int32_t h, uint32_t rgba);
void zrt_ui_draw_text(uint64_t ui, int32_t x, int32_t y, zstr s, uint32_t rgba, int32_t scale);
uint32_t zrt_ui_pixel(uint64_t ui, int32_t x, int32_t y);
void zrt_ui_present(uint64_t ui);
int32_t zrt_ui_poll(uint64_t ui, zrt_ui_event *out);
/* Z-friendly event accessor: writes 5 x i32 (kind,a,b,c,d) at `out`. */
int32_t zrt_ui_poll_raw(uint64_t ui, uint8_t *out);
void zrt_ui_inject_key(uint64_t ui, int32_t key);
void zrt_ui_inject_mouse(uint64_t ui, int32_t x, int32_t y, int32_t buttons);
void zrt_ui_inject_close(uint64_t ui);
uint64_t zrt_ui_frame_count(uint64_t ui);
int32_t zrt_ui_error(void);

/* Backend of the most recent zrt_ui_open() on this thread:
 * 0 = headless framebuffer, 1 = X11 window. Before any open: 0.
 * X11 is attempted only when DISPLAY is set and ZRT_UI_HEADLESS is unset; on
 * connect/auth/setup failure zrt_ui_open falls back to headless (mode stays 0,
 * zrt_ui_error() reports ZRT_ERR_UI_X11). */
int32_t zrt_ui_mode(void);

/* ------------------------------------------------------------------------- */
/* Checked arithmetic (§13.4 checks stay enabled in every build mode)        */
/* ------------------------------------------------------------------------- */

#if defined(ZRT_ABLATE_CHECKS)
/* -------------------------------------------------------------------------
 * RESEARCH-ONLY ablation mode (§8.4.2): checked arithmetic degrades to plain
 * C arithmetic so benchmarks can measure the "no checks" baseline.
 * DO NOT ship this: §8.4.4 requires overflow/bounds checks in every product
 * build. Signatures are identical to the checked helpers so generated C is
 * byte-identical between safe and ablated builds.
 * ------------------------------------------------------------------------- */
#define ZRT_DEF_ABLATED(SFX, T)                                                \
    static inline T zrt_add_##SFX(T a, T b) { return (T)(a + b); }             \
    static inline T zrt_sub_##SFX(T a, T b) { return (T)(a - b); }             \
    static inline T zrt_mul_##SFX(T a, T b) { return (T)(a * b); }             \
    static inline T zrt_div_##SFX(T a, T b) { return (T)(a / b); }             \
    static inline T zrt_rem_##SFX(T a, T b) { return (T)(a % b); }             \
    static inline T zrt_neg_##SFX(T a) { return (T)(-a); }                     \
    static inline T zrt_shl_##SFX(T a, uint32_t s) { return (T)(a << s); }     \
    static inline T zrt_shr_##SFX(T a, uint32_t s) { return (T)(a >> s); }

/* Unsigned subtype used only by the checked (non-ablated) signed shl helper. */
typedef uint8_t typename_u_i8;
typedef uint16_t typename_u_i16;
typedef uint32_t typename_u_i32;
typedef uint64_t typename_u_i64;

ZRT_DEF_ABLATED(i8, int8_t)
ZRT_DEF_ABLATED(i16, int16_t)
ZRT_DEF_ABLATED(i32, int32_t)
ZRT_DEF_ABLATED(i64, int64_t)
ZRT_DEF_ABLATED(u8, uint8_t)
ZRT_DEF_ABLATED(u16, uint16_t)
ZRT_DEF_ABLATED(u32, uint32_t)
ZRT_DEF_ABLATED(u64, uint64_t)

#undef ZRT_DEF_ABLATED

#elif defined(__clang__) || defined(__GNUC__)

#define ZRT_DEF_CHECKED_SUB_MUL(SFX, T)                                       \
    static inline T zrt_sub_##SFX(T a, T b) {                                 \
        T r;                                                                  \
        if (__builtin_sub_overflow(a, b, &r)) zrt_panic_overflow();           \
        return r;                                                             \
    }                                                                         \
    static inline T zrt_mul_##SFX(T a, T b) {                                 \
        T r;                                                                  \
        if (__builtin_mul_overflow(a, b, &r)) zrt_panic_overflow();           \
        return r;                                                             \
    }

#define ZRT_DEF_CHECKED_SIGNED(SFX, T, MINV)                                  \
    static inline T zrt_add_##SFX(T a, T b) {                                 \
        T r;                                                                  \
        if (__builtin_add_overflow(a, b, &r)) zrt_panic_overflow();           \
        return r;                                                             \
    }                                                                         \
    ZRT_DEF_CHECKED_SUB_MUL(SFX, T)                                           \
    static inline T zrt_div_##SFX(T a, T b) {                                 \
        if (b == 0) zrt_panic_arithmetic("division by zero");                 \
        if (a == (T)(MINV) && b == (T)-1)                                     \
            zrt_panic_overflow();                                             \
        return (T)(a / b);                                                    \
    }                                                                         \
    static inline T zrt_rem_##SFX(T a, T b) {                                 \
        if (b == 0) zrt_panic_arithmetic("remainder by zero");                \
        if (a == (T)(MINV) && b == (T)-1)                                     \
            zrt_panic_overflow();                                             \
        return (T)(a % b);                                                    \
    }                                                                         \
    static inline T zrt_neg_##SFX(T a) {                                      \
        T r;                                                                  \
        if (__builtin_sub_overflow((T)0, a, &r)) zrt_panic_overflow();        \
        return r;                                                             \
    }                                                                         \
    static inline T zrt_shl_##SFX(T a, uint32_t s) {                          \
        if (s >= (uint32_t)(sizeof(T) * 8))                                   \
            zrt_panic_arithmetic("shift amount out of range");                \
        return (T)((T)((typename_u_##SFX)a) << s);                            \
    }                                                                         \
    static inline T zrt_shr_##SFX(T a, uint32_t s) {                          \
        if (s >= (uint32_t)(sizeof(T) * 8))                                   \
            zrt_panic_arithmetic("shift amount out of range");                \
        return (T)(a >> s);                                                   \
    }

/* Unsigned instantiation needs its own shl (no UB concern beyond width). */
#define ZRT_DEF_CHECKED_UNSIGNED(SFX, T)                                      \
    static inline T zrt_add_##SFX(T a, T b) {                                 \
        T r;                                                                  \
        if (__builtin_add_overflow(a, b, &r)) zrt_panic_overflow();           \
        return r;                                                             \
    }                                                                         \
    ZRT_DEF_CHECKED_SUB_MUL(SFX, T)                                           \
    static inline T zrt_div_##SFX(T a, T b) {                                 \
        if (b == 0) zrt_panic_arithmetic("division by zero");                 \
        return (T)(a / b);                                                    \
    }                                                                         \
    static inline T zrt_rem_##SFX(T a, T b) {                                 \
        if (b == 0) zrt_panic_arithmetic("remainder by zero");                \
        return (T)(a % b);                                                    \
    }                                                                         \
    static inline T zrt_shl_##SFX(T a, uint32_t s) {                          \
        if (s >= (uint32_t)(sizeof(T) * 8))                                   \
            zrt_panic_arithmetic("shift amount out of range");                \
        return (T)(a << s);                                                   \
    }                                                                         \
    static inline T zrt_shr_##SFX(T a, uint32_t s) {                          \
        if (s >= (uint32_t)(sizeof(T) * 8))                                   \
            zrt_panic_arithmetic("shift amount out of range");                \
        return (T)(a >> s);                                                   \
    }

/* Map each signed type to its unsigned counterpart for the shl cast. */
typedef uint8_t typename_u_i8;
typedef uint16_t typename_u_i16;
typedef uint32_t typename_u_i32;
typedef uint64_t typename_u_i64;

ZRT_DEF_CHECKED_SIGNED(i8, int8_t, INT8_MIN)
ZRT_DEF_CHECKED_SIGNED(i16, int16_t, INT16_MIN)
ZRT_DEF_CHECKED_SIGNED(i32, int32_t, INT32_MIN)
ZRT_DEF_CHECKED_SIGNED(i64, int64_t, INT64_MIN)
ZRT_DEF_CHECKED_UNSIGNED(u8, uint8_t)
ZRT_DEF_CHECKED_UNSIGNED(u16, uint16_t)
ZRT_DEF_CHECKED_UNSIGNED(u32, uint32_t)
ZRT_DEF_CHECKED_UNSIGNED(u64, uint64_t)

#undef ZRT_DEF_CHECKED_SUB_MUL
#undef ZRT_DEF_CHECKED_SIGNED
#undef ZRT_DEF_CHECKED_UNSIGNED

#endif /* __clang__ || __GNUC__ */

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* ZRT_H */
