/* zrt.c — Z language C runtime implementation.
 *
 * OWNER: backend teammate (M1 core) / runtime teammate (M2-9a structured
 * concurrency, M2-9b channels — at the end of this file). Build:
 * zig cc -std=c11 -O2 -Wall -Wextra -Werror [-pthread]
 * Design rules (docs/m1-language.md §13):
 *   - panic path: no heap allocation, no printf formatting, static messages.
 *   - safety checks are never compiled out (§8.4), so checked arithmetic lives
 *     in this runtime and is always active.
 *   - text search has a real SIMD path (SSE2 baseline / AVX2 when the
 *     translation unit is built for it) plus a scalar reference used for
 *     differential tests and benchmarking.
 */
/* POSIX feature-test selection: clock_gettime/nanosleep/pthread_condattr_setclock
 * must be visible under the strict -std=c11 used by the build gate. */
#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif

#include "zrt.h"

#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#if defined(__SSE2__) || defined(_M_X64) || defined(__x86_64__)
#define ZRT_HAVE_SSE2 1
#include <emmintrin.h>
#endif
#if defined(__AVX2__)
#define ZRT_HAVE_AVX2 1
#include <immintrin.h>
#endif

/* ------------------------------------------------------------------------- */
/* Panic (§8.4.3, §13.5)                                                     */
/* ------------------------------------------------------------------------- */

static zstr zrt_cstr(const char *s) {
    zstr r;
    r.ptr = (const uint8_t *)s;
    r.len = strlen(s);
    return r;
}

void zrt_panic(zstr msg) {
    static const char prefix[] = "z panic: ";
    fputs(prefix, stderr);
    if (msg.ptr != NULL && msg.len != 0) {
        fwrite(msg.ptr, 1, msg.len, stderr);
    }
    fputc('\n', stderr);
    fflush(NULL);
    abort();
}

void zrt_panic_bounds(void) {
    zrt_panic(zrt_cstr("index out of bounds"));
}

void zrt_panic_overflow(void) {
    zrt_panic(zrt_cstr("integer overflow"));
}

void zrt_panic_arithmetic(const char *what) {
    zrt_panic(zrt_cstr(what != NULL ? what : "arithmetic error"));
}

/* ------------------------------------------------------------------------- */
/* Printing builtins (§7)                                                    */
/* ------------------------------------------------------------------------- */

void zrt_print(zstr s) {
    if (s.len != 0 && s.ptr != NULL) {
        fwrite(s.ptr, 1, s.len, stdout);
    }
}

void zrt_println(zstr s) {
    zrt_print(s);
    fputc('\n', stdout);
}

void zrt_print_i(int64_t v) {
    char buf[32];
    uint64_t mag;
    size_t pos = sizeof(buf);
    if (v < 0) {
        mag = (uint64_t)(-(v + 1)) + 1u;
    } else {
        mag = (uint64_t)v;
    }
    if (mag == 0) {
        buf[--pos] = '0';
    } else {
        while (mag != 0) {
            buf[--pos] = (char)('0' + (int)(mag % 10u));
            mag /= 10u;
        }
    }
    if (v < 0) buf[--pos] = '-';
    fwrite(buf + pos, 1, sizeof(buf) - pos, stdout);
}

void zrt_print_u(uint64_t v) {
    char buf[32];
    size_t pos = sizeof(buf);
    if (v == 0) {
        buf[--pos] = '0';
    } else {
        while (v != 0) {
            buf[--pos] = (char)('0' + (int)(v % 10u));
            v /= 10u;
        }
    }
    fwrite(buf + pos, 1, sizeof(buf) - pos, stdout);
}

void zrt_print_f(double v) {
    char buf[64];
    int n = snprintf(buf, sizeof(buf), "%g", v);
    if (n > 0) {
        size_t len = (size_t)n < sizeof(buf) ? (size_t)n : sizeof(buf) - 1;
        fwrite(buf, 1, len, stdout);
    }
}

void zrt_print_b(bool v) {
    if (v) {
        fwrite("true", 1, 4, stdout);
    } else {
        fwrite("false", 1, 5, stdout);
    }
}

void zrt_print_ch(char v) {
    fputc((int)v, stdout);
}

void zrt_eprint(zstr s) {
    if (s.len != 0 && s.ptr != NULL) {
        fwrite(s.ptr, 1, s.len, stderr);
    }
}

void zrt_eprintln(zstr s) {
    zrt_eprint(s);
    fputc('\n', stderr);
}

void zrt_flush(void) {
    fflush(NULL);
}

void zrt_uncaught_error(uint32_t code) {
    static const char prefix[] = "z: uncaught error: ";
    const char *name = zrt_error_name(code);
    fputs(prefix, stderr);
    fputs(name, stderr);
    fputc('\n', stderr);
    fflush(NULL);
}

/* ------------------------------------------------------------------------- */
/* Allocation builtins (§7) — 16-byte aligned                                */
/* ------------------------------------------------------------------------- */

#define ZRT_ALIGN 16u

static size_t zrt_round_up(size_t n) {
    return (n + (ZRT_ALIGN - 1u)) & ~(size_t)(ZRT_ALIGN - 1u);
}

void *zrt_alloc(size_t n) {
    size_t size = zrt_round_up(n);
    if (size == 0) size = ZRT_ALIGN;
#if defined(_WIN32)
    return _aligned_malloc(size, ZRT_ALIGN);
#else
    {
        void *p = aligned_alloc(ZRT_ALIGN, size);
        if (p == NULL && size == ZRT_ALIGN) return NULL;
        return p;
    }
#endif
}

void zrt_free(void *p, size_t n) {
    (void)n; /* kept for API symmetry; the allocator owns the real size */
    if (p == NULL) return;
#if defined(_WIN32)
    _aligned_free(p);
#else
    free(p);
#endif
}

void *zrt_realloc(void *p, size_t old_n, size_t new_n) {
    void *q = zrt_alloc(new_n);
    if (q == NULL) return NULL;
    if (p != NULL) {
        size_t copy = old_n < new_n ? old_n : new_n;
        memcpy(q, p, copy);
        zrt_free(p, old_n);
    }
    return q;
}

/* ------------------------------------------------------------------------- */
/* Minimal bump arena (§14.2 explicit allocators)                            */
/* ------------------------------------------------------------------------- */

struct zrt_arena_chunk {
    zrt_arena_chunk *next;
    size_t used;
    size_t cap;
    /* payload follows, 16-byte aligned */
};

#define ZRT_ARENA_HDR ((size_t)((sizeof(zrt_arena_chunk) + (ZRT_ALIGN - 1u)) & ~(size_t)(ZRT_ALIGN - 1u)))

void zrt_arena_init(zrt_arena *a, size_t chunk_size) {
    if (a == NULL) return;
    a->head = NULL;
    a->chunk_size = chunk_size < 4096u ? 4096u : chunk_size;
}

static zrt_arena_chunk *zrt_arena_new_chunk(size_t cap) {
    zrt_arena_chunk *c = (zrt_arena_chunk *)malloc(ZRT_ARENA_HDR + cap);
    if (c == NULL) return NULL;
    c->next = NULL;
    c->used = 0;
    c->cap = cap;
    return c;
}

void *zrt_arena_alloc(zrt_arena *a, size_t n) {
    size_t need = zrt_round_up(n);
    if (need == 0) need = ZRT_ALIGN;
    if (a == NULL) return NULL;
    if (a->head == NULL || a->head->cap - a->head->used < need) {
        size_t cap = a->chunk_size;
        if (cap < need) cap = need;
        zrt_arena_chunk *c = zrt_arena_new_chunk(cap);
        if (c == NULL) return NULL;
        c->next = a->head;
        a->head = c;
    }
    {
        uint8_t *base = (uint8_t *)(a->head) + ZRT_ARENA_HDR;
        void *p = base + a->head->used;
        a->head->used += need;
        return p;
    }
}

void zrt_arena_reset(zrt_arena *a) {
    if (a == NULL) return;
    while (a->head != NULL) {
        zrt_arena_chunk *next = a->head->next;
        free(a->head);
        a->head = next;
    }
}

void zrt_arena_deinit(zrt_arena *a) {
    zrt_arena_reset(a);
    if (a != NULL) a->chunk_size = 0;
}

/* ------------------------------------------------------------------------- */
/* String helpers                                                            */
/* ------------------------------------------------------------------------- */

bool zrt_str_eq(zstr a, zstr b) {
    if (a.len != b.len) return false;
    if (a.len == 0) return true;
    if (a.ptr == NULL || b.ptr == NULL) return false;
    return memcmp(a.ptr, b.ptr, a.len) == 0;
}

int zrt_str_cmp(zstr a, zstr b) {
    size_t n = a.len < b.len ? a.len : b.len;
    int c = 0;
    if (n != 0 && a.ptr != NULL && b.ptr != NULL) c = memcmp(a.ptr, b.ptr, n);
    if (c != 0) return c < 0 ? -1 : 1;
    if (a.len == b.len) return 0;
    return a.len < b.len ? -1 : 1;
}

bool zrt_str_starts_with(zstr hay, zstr prefix) {
    if (prefix.len > hay.len) return false;
    if (prefix.len == 0) return true;
    if (hay.ptr == NULL || prefix.ptr == NULL) return false;
    return memcmp(hay.ptr, prefix.ptr, prefix.len) == 0;
}

bool zrt_str_ends_with(zstr hay, zstr suffix) {
    if (suffix.len > hay.len) return false;
    if (suffix.len == 0) return true;
    if (hay.ptr == NULL || suffix.ptr == NULL) return false;
    return memcmp(hay.ptr + (hay.len - suffix.len), suffix.ptr, suffix.len) == 0;
}

bool zrt_str_contains(zstr hay, zstr needle) {
    return zrt_str_find_at(hay.ptr, hay.len, needle.ptr, needle.len, 0) != (size_t)-1;
}

zstr zrt_str_sub(zstr hay, size_t start, size_t end) {
    zstr r;
    if (start > end || end > hay.len) {
        zrt_panic_bounds();
    }
    r.ptr = hay.ptr == NULL ? NULL : hay.ptr + start;
    r.len = end - start;
    return r;
}

zstr zrt_str_from(zstr hay, size_t start) {
    return zrt_str_sub(hay, start, hay.len);
}

uint8_t zrt_str_at(zstr s, size_t i) {
    if (i >= s.len || s.ptr == NULL) {
        zrt_panic_bounds();
    }
    return s.ptr[i];
}

size_t zrt_utf8_decode(const uint8_t *p, size_t len, uint32_t *cp) {
    uint32_t c;
    if (p == NULL || len == 0 || cp == NULL) return 0;
    c = p[0];
    if (c < 0x80u) {
        *cp = c;
        return 1;
    }
    if ((c & 0xE0u) == 0xC0u) {
        if (len < 2 || (p[1] & 0xC0u) != 0x80u) return 0;
        *cp = ((c & 0x1Fu) << 6) | (p[1] & 0x3Fu);
        return *cp < 0x80u ? 0 : 2;
    }
    if ((c & 0xF0u) == 0xE0u) {
        if (len < 3 || (p[1] & 0xC0u) != 0x80u || (p[2] & 0xC0u) != 0x80u) return 0;
        *cp = ((c & 0x0Fu) << 12) | ((p[1] & 0x3Fu) << 6) | (p[2] & 0x3Fu);
        return (*cp < 0x800u || (*cp >= 0xD800u && *cp <= 0xDFFFu)) ? 0 : 3;
    }
    if ((c & 0xF8u) == 0xF0u) {
        if (len < 4 || (p[1] & 0xC0u) != 0x80u || (p[2] & 0xC0u) != 0x80u ||
            (p[3] & 0xC0u) != 0x80u) {
            return 0;
        }
        *cp = ((c & 0x07u) << 18) | ((p[1] & 0x3Fu) << 12) | ((p[2] & 0x3Fu) << 6) |
              (p[3] & 0x3Fu);
        return (*cp < 0x10000u || *cp > 0x10FFFFu) ? 0 : 4;
    }
    return 0;
}

size_t zrt_utf8_encode(uint32_t cp, uint8_t *dst, size_t cap) {
    if (dst == NULL) return 0;
    if (cp < 0x80u) {
        if (cap < 1) return 0;
        dst[0] = (uint8_t)cp;
        return 1;
    }
    if (cp < 0x800u) {
        if (cap < 2) return 0;
        dst[0] = (uint8_t)(0xC0u | (cp >> 6));
        dst[1] = (uint8_t)(0x80u | (cp & 0x3Fu));
        return 2;
    }
    if (cp >= 0xD800u && cp <= 0xDFFFu) return 0;
    if (cp < 0x10000u) {
        if (cap < 3) return 0;
        dst[0] = (uint8_t)(0xE0u | (cp >> 12));
        dst[1] = (uint8_t)(0x80u | ((cp >> 6) & 0x3Fu));
        dst[2] = (uint8_t)(0x80u | (cp & 0x3Fu));
        return 3;
    }
    if (cp <= 0x10FFFFu) {
        if (cap < 4) return 0;
        dst[0] = (uint8_t)(0xF0u | (cp >> 18));
        dst[1] = (uint8_t)(0x80u | ((cp >> 12) & 0x3Fu));
        dst[2] = (uint8_t)(0x80u | ((cp >> 6) & 0x3Fu));
        dst[3] = (uint8_t)(0x80u | (cp & 0x3Fu));
        return 4;
    }
    return 0;
}

/* ------------------------------------------------------------------------- */
/* Text search (§8.2)                                                        */
/* ------------------------------------------------------------------------- */

size_t zrt_str_find_naive_at(const uint8_t *hay, size_t hlen,
                             const uint8_t *needle, size_t nlen, size_t start) {
    size_t last;
    size_t i;
    if (start > hlen) return (size_t)-1;
    if (nlen == 0) return start;
    if (hay == NULL || needle == NULL) return (size_t)-1;
    if (nlen > hlen - start) return (size_t)-1;
    last = hlen - nlen;
    for (i = start; i <= last; i++) {
        if (hay[i] == needle[0] && memcmp(hay + i, needle, nlen) == 0) return i;
    }
    return (size_t)-1;
}

#if defined(ZRT_HAVE_SSE2)
/* 16-byte first-byte scan; verify candidates with memcmp. */
static size_t zrt_find_sse2(const uint8_t *hay, size_t hlen,
                            const uint8_t *needle, size_t nlen, size_t start) {
    const size_t last = hlen - nlen;
    const __m128i firstv = _mm_set1_epi8((char)needle[0]);
    size_t i = start;
    while (i < hlen && i + 16 <= hlen) {
        __m128i block = _mm_loadu_si128((const __m128i *)(const void *)(hay + i));
        uint32_t mask = (uint32_t)_mm_movemask_epi8(_mm_cmpeq_epi8(block, firstv));
        while (mask != 0) {
            unsigned bit = (unsigned)__builtin_ctz(mask);
            size_t cand = i + (size_t)bit;
            if (cand > last) return (size_t)-1;
            if (hay[cand] == needle[0] && memcmp(hay + cand, needle, nlen) == 0) {
                return cand;
            }
            mask &= mask - 1u;
        }
        i += 16;
    }
    for (; i <= last; i++) {
        if (hay[i] == needle[0] && memcmp(hay + i, needle, nlen) == 0) return i;
    }
    return (size_t)-1;
}
#endif

#if defined(ZRT_HAVE_AVX2)
/* 32-byte first-byte scan (used when built with -mavx2). */
static size_t zrt_find_avx2(const uint8_t *hay, size_t hlen,
                            const uint8_t *needle, size_t nlen, size_t start) {
    const size_t last = hlen - nlen;
    const __m256i firstv = _mm256_set1_epi8((char)needle[0]);
    size_t i = start;
    while (i < hlen && i + 32 <= hlen) {
        __m256i block = _mm256_loadu_si256((const __m256i *)(const void *)(hay + i));
        uint32_t mask = (uint32_t)_mm256_movemask_epi8(_mm256_cmpeq_epi8(block, firstv));
        while (mask != 0) {
            unsigned bit = (unsigned)__builtin_ctz(mask);
            size_t cand = i + (size_t)bit;
            if (cand > last) return (size_t)-1;
            if (hay[cand] == needle[0] && memcmp(hay + cand, needle, nlen) == 0) {
                return cand;
            }
            mask &= mask - 1u;
        }
        i += 32;
    }
    for (; i <= last; i++) {
        if (hay[i] == needle[0] && memcmp(hay + i, needle, nlen) == 0) return i;
    }
    return (size_t)-1;
}
#endif

size_t zrt_str_find_at(const uint8_t *hay, size_t hlen,
                       const uint8_t *needle, size_t nlen, size_t start) {
    if (start > hlen) return (size_t)-1;
    if (nlen == 0) return start;
    if (hay == NULL || needle == NULL) return (size_t)-1;
    if (nlen > hlen - start) return (size_t)-1;
#if defined(ZRT_HAVE_AVX2)
    /* 32-byte scans for long inputs, 16-byte SSE2 for the tail/short inputs. */
    if (hlen - start >= 32) return zrt_find_avx2(hay, hlen, needle, nlen, start);
#endif
#if defined(ZRT_HAVE_SSE2)
    if (hlen - start >= 16) return zrt_find_sse2(hay, hlen, needle, nlen, start);
#endif
    return zrt_str_find_naive_at(hay, hlen, needle, nlen, start);
}

/* Canonical team ABI: isize result, -1 when not found (lead decision v1.2). */
ptrdiff_t zrt_str_find_simd(zstr hay, zstr needle) {
    return zrt_find_from(hay, needle, 0);
}

ptrdiff_t zrt_str_find_naive(zstr hay, zstr needle) {
    size_t idx = zrt_str_find_naive_at(hay.ptr, hay.len, needle.ptr, needle.len, 0);
    if (idx == (size_t)-1) return (ptrdiff_t)-1;
    if (idx > (size_t)PTRDIFF_MAX) return (ptrdiff_t)-1;
    return (ptrdiff_t)idx;
}

ptrdiff_t zrt_find(zstr hay, zstr needle) {
    return zrt_find_from(hay, needle, 0);
}

ptrdiff_t zrt_find_from(zstr hay, zstr needle, size_t start) {
    size_t idx = zrt_str_find_at(hay.ptr, hay.len, needle.ptr, needle.len, start);
    if (idx == (size_t)-1) return (ptrdiff_t)-1;
    if (idx > (size_t)PTRDIFF_MAX) return (ptrdiff_t)-1;
    return (ptrdiff_t)idx;
}

/* ------------------------------------------------------------------------- */
/* Error-code registry                                                       */
/* ------------------------------------------------------------------------- */

#define ZRT_MAX_ERRORS 512u

static zrt_error_entry g_errors[ZRT_MAX_ERRORS];
static size_t g_error_count;

void zrt_register_errors(const zrt_error_entry *entries, size_t n) {
    size_t i;
    if (entries == NULL) return;
    for (i = 0; i < n && g_error_count < ZRT_MAX_ERRORS; i++) {
        g_errors[g_error_count].code = entries[i].code;
        g_errors[g_error_count].name = entries[i].name;
        g_error_count++;
    }
}

const char *zrt_error_name(uint32_t code) {
    size_t i;
    if (code == ZRT_ERR_OUT_OF_MEMORY) return "OutOfMemory";
    if (code == ZRT_ERR_CANCELLED) return "cancelled";
    if (code == ZRT_ERR_THREAD_LIMIT) return "ThreadLimit";
    if (code == ZRT_ERR_SPAWN_FAILED) return "SpawnFailed";
    if (code == ZRT_ERR_CHAN_CLOSED) return "ChannelClosed";
    if (code == ZRT_ERR_WOULD_BLOCK) return "WouldBlock";
    if (code == ZRT_ERR_CHAN_INVALID) return "ChannelInvalid";
    if (code == 0u) return "ok";
    for (i = 0; i < g_error_count; i++) {
        if (g_errors[i].code == code) return g_errors[i].name;
    }
    return "unknown error";
}

uint32_t zrt_error_code(const char *name) {
    size_t i;
    if (name == NULL) return 0u;
    /* The generated program's own interning table wins: a program that names
     * an error `cancelled` gets its own (small) code back, which is what the
     * cancellation helpers must return and recognise. */
    for (i = 0; i < g_error_count; i++) {
        if (strcmp(g_errors[i].name, name) == 0) return g_errors[i].code;
    }
    if (strcmp(name, "OutOfMemory") == 0) return ZRT_ERR_OUT_OF_MEMORY;
    if (strcmp(name, "cancelled") == 0) return ZRT_ERR_CANCELLED;
    if (strcmp(name, "ThreadLimit") == 0) return ZRT_ERR_THREAD_LIMIT;
    if (strcmp(name, "SpawnFailed") == 0) return ZRT_ERR_SPAWN_FAILED;
    if (strcmp(name, "ChannelClosed") == 0) return ZRT_ERR_CHAN_CLOSED;
    if (strcmp(name, "WouldBlock") == 0) return ZRT_ERR_WOULD_BLOCK;
    if (strcmp(name, "ChannelInvalid") == 0) return ZRT_ERR_CHAN_INVALID;
    return 0u;
}

/* ------------------------------------------------------------------------- */
/* Structured concurrency (RFC-0009, M2-9a)                                  */
/*                                                                           */
/* Carrier: one POSIX thread per spawn/detach (transitional v1; the §10.2    */
/* async runtime replaces the carrier in M3 without changing these APIs).    */
/* Cancellation is cooperative: flags only, never pthread_cancel.            */
/* All error-path failures are reported through reserved small codes and use */
/* no formatting; only zrt_scope_enter() can abort (allocation of the scope   */
/* itself, reported with a static zero-allocation panic).                    */
/* ------------------------------------------------------------------------- */

typedef struct zrt_task_ctx {
    zrt_scope *scope;          /* owning scope; NULL for detached tasks      */
    void *(*fn)(void *);       /* generated thunk: returns error in low bits */
    void *args;                /* runtime-owned copy of the caller's block   */
    pthread_t thread;          /* joinable handle (attached tasks only)      */
    uint64_t tid;              /* runtime thread id assigned at spawn time   */
} zrt_task_ctx;

struct zrt_scope {
    zrt_scope *parent;         /* TLS scope stack parent (NULL at outermost)  */
    pthread_mutex_t mu;        /* protects tasks[]/first_err and left checks  */
    zrt_task_ctx **tasks;      /* joinable child tasks, in spawn order        */
    size_t task_count;
    size_t task_cap;
    uint32_t first_err;        /* first non-cancelled child error (0 = none)  */
    int cancel;                /* __atomic: cooperative cancel flag           */
    int left;                  /* __atomic: leave() already ran (idempotency) */
    zrt_scope *retired_next;   /* per-thread retired list, see leave()        */
};

static _Thread_local zrt_scope *zrt_tls_scope;   /* current scope stack */
static _Thread_local zrt_scope *zrt_tls_retired; /* left scopes, freed on next enter */
static _Thread_local uint64_t zrt_tls_tid;       /* this thread's runtime id */

static int zrt_live_threads;         /* __atomic: live runtime-managed threads */
static uint64_t zrt_next_tid = 1u;   /* __atomic: next runtime thread id       */

/* Cancellation code resolution: the generated program may register its own
 * `cancelled` error name; if it did, that code is the one to return/recognise.
 * Otherwise the reserved ZRT_ERR_CANCELLED is used. Only reached on the cold
 * cancellation path, so the registry scan is fine. */
static uint32_t zrt_cancelled_error_code(void) {
    uint32_t code = zrt_error_code("cancelled");
    return code != 0u ? code : ZRT_ERR_CANCELLED;
}

static int zrt_is_cancelled_code(uint32_t code) {
    if (code == 0u) return 0;
    if (code == ZRT_ERR_CANCELLED) return 1;
    return code == zrt_error_code("cancelled");
}

/* ------------------------------------------------------------------------- */
/* Live-thread accounting (ZRT_MAX_THREADS, 256 by default)                  */
/* ------------------------------------------------------------------------- */

static int zrt_thread_reserve(void) {
    int live = __atomic_fetch_add(&zrt_live_threads, 1, __ATOMIC_SEQ_CST);
    if (live >= (int)ZRT_MAX_THREADS) {
        __atomic_fetch_sub(&zrt_live_threads, 1, __ATOMIC_SEQ_CST);
        return 0;
    }
    return 1;
}

static void zrt_thread_release(void) {
    __atomic_fetch_sub(&zrt_live_threads, 1, __ATOMIC_SEQ_CST);
}

size_t zrt_thread_limit(void) {
    return (size_t)ZRT_MAX_THREADS;
}

int zrt_thread_count(void) {
    return __atomic_load_n(&zrt_live_threads, __ATOMIC_SEQ_CST);
}

uint64_t zrt_thread_id(void) {
    if (zrt_tls_tid == 0u) {
        zrt_tls_tid = __atomic_fetch_add(&zrt_next_tid, 1u, __ATOMIC_SEQ_CST);
    }
    return zrt_tls_tid;
}

/* ------------------------------------------------------------------------- */
/* Task entry + thread creation                                              */
/* ------------------------------------------------------------------------- */

static void zrt_scope_cancel_impl(zrt_scope *scope);

static void *zrt_task_main(void *arg) {
    zrt_task_ctx *ctx = (zrt_task_ctx *)arg;
    zrt_scope *scope = ctx->scope;
    zrt_scope *saved_scope = zrt_tls_scope;
    uint64_t saved_tid = zrt_tls_tid;
    void *(*fn)(void *) = ctx->fn;
    void *args = ctx->args;
    uint32_t err;

    /* The child observes cancellation through the scope that spawned it (and
     * through any nested scopes it enters itself). */
    zrt_tls_scope = scope;
    zrt_tls_tid = ctx->tid;

    err = (uint32_t)(uintptr_t)fn(args);

    zrt_tls_scope = saved_scope;
    zrt_tls_tid = saved_tid;
    free(args);
    ctx->args = NULL;

    if (scope != NULL && err != 0u && !zrt_is_cancelled_code(err)) {
        /* First non-cancelled child error is recorded and cancels siblings. */
        pthread_mutex_lock(&scope->mu);
        if (scope->first_err == 0u) scope->first_err = err;
        pthread_mutex_unlock(&scope->mu);
        zrt_scope_cancel_impl(scope);
    }

    zrt_thread_release();
    if (scope == NULL) {
        free(ctx); /* detached task owns its context */
    }
    return NULL;
}

/* Start zrt_task_main on a fresh thread. On success the caller owns ctx for
 * attached tasks (and must not touch it for detached ones). */
static int zrt_thread_start(zrt_task_ctx *ctx, int detached) {
    pthread_attr_t attr;
    pthread_t thread;
    int rc;

    rc = pthread_attr_init(&attr);
    if (rc != 0) return -1;
    (void)pthread_attr_setstacksize(&attr, (size_t)ZRT_THREAD_STACK);
    rc = pthread_create(&thread, &attr, zrt_task_main, ctx);
    pthread_attr_destroy(&attr);
    if (rc != 0) return -1;
    if (detached) {
        (void)pthread_detach(thread);
    } else {
        ctx->thread = thread;
    }
    return 0;
}

/* Copy the caller's args block. Returns NULL for a zero-sized block, and sets
 * *ok to 0 on failure (args_size != 0 but args == NULL or malloc failure). */
static void *zrt_copy_args(void *args, size_t args_size, int *ok) {
    void *copy;
    *ok = 0;
    if (args_size == 0u) return NULL;
    if (args == NULL) return NULL;
    copy = malloc(args_size);
    if (copy == NULL) return NULL;
    memcpy(copy, args, args_size);
    *ok = 1;
    return copy;
}

/* ------------------------------------------------------------------------- */
/* Scope stack + spawn/detach                                                */
/* ------------------------------------------------------------------------- */

static void zrt_scope_free_retired(void) {
    zrt_scope *s = zrt_tls_retired;
    while (s != NULL) {
        zrt_scope *next = s->retired_next;
        /* The mutex is destroyed here (not in leave) so that a defensive
         * `spawn` attempted after leave hits a valid, already-left scope and
         * returns ZRT_ERR_SPAWN_FAILED instead of touching freed memory. */
        pthread_mutex_destroy(&s->mu);
        free(s);
        s = next;
    }
    zrt_tls_retired = NULL;
}

static void zrt_scope_pop(zrt_scope *scope) {
    zrt_scope *s;
    if (zrt_tls_scope == scope) {
        zrt_tls_scope = scope->parent;
        return;
    }
    /* Defensive: tolerate out-of-order leave by re-linking the stack. */
    for (s = zrt_tls_scope; s != NULL; s = s->parent) {
        if (s->parent == scope) {
            s->parent = scope->parent;
            return;
        }
    }
}

zrt_scope *zrt_scope_enter(void) {
    zrt_scope *scope;
    zrt_scope_free_retired();
    scope = (zrt_scope *)malloc(sizeof *scope);
    if (scope == NULL) zrt_panic(zrt_cstr("out of memory allocating scope"));
    memset(scope, 0, sizeof *scope);
    if (pthread_mutex_init(&scope->mu, NULL) != 0) {
        free(scope);
        zrt_panic(zrt_cstr("failed to initialize scope mutex"));
    }
    scope->parent = zrt_tls_scope;
    zrt_tls_scope = scope;
    return scope;
}

static void zrt_scope_cancel_impl(zrt_scope *scope) {
    if (scope == NULL) return;
    __atomic_store_n(&scope->cancel, 1, __ATOMIC_SEQ_CST);
}

void zrt_scope_cancel(zrt_scope *scope) {
    zrt_scope_cancel_impl(scope);
}

int zrt_check_cancelled(void) {
    zrt_scope *s = zrt_tls_scope;
    while (s != NULL) {
        if (__atomic_load_n(&s->cancel, __ATOMIC_SEQ_CST) != 0) {
            return (int)zrt_cancelled_error_code();
        }
        s = s->parent;
    }
    return 0;
}

int zrt_scope_leave(zrt_scope *scope) {
    zrt_task_ctx **tasks;
    size_t count;
    size_t i;
    int expected = 0;
    uint32_t err;

    if (scope == NULL) return 0;

    /* Idempotent: repeated leave() before the next scope_enter() on this
     * thread returns the same error code without touching freed resources. */
    if (!__atomic_compare_exchange_n(&scope->left, &expected, 1, 0,
                                     __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST)) {
        return (int)scope->first_err;
    }

    zrt_scope_pop(scope);

    /* Snapshot the task list; spawn() checks `left` under the same mutex, so
     * no new task can be appended after this point. */
    pthread_mutex_lock(&scope->mu);
    tasks = scope->tasks;
    count = scope->task_count;
    scope->tasks = NULL;
    scope->task_count = 0;
    scope->task_cap = 0;
    pthread_mutex_unlock(&scope->mu);

    for (i = 0; i < count; i++) {
        if (pthread_join(tasks[i]->thread, NULL) != 0) {
            zrt_panic(zrt_cstr("failed to join scope task"));
        }
        free(tasks[i]);
    }
    free(tasks);

    err = scope->first_err;
    scope->retired_next = zrt_tls_retired;
    zrt_tls_retired = scope;
    return (int)err;
}

int zrt_spawn(zrt_scope *scope, void *(*fn)(void *), void *args, size_t args_size) {
    zrt_task_ctx *ctx;
    void *args_copy;
    int args_ok;
    size_t new_cap;

    if (scope == NULL || fn == NULL) return (int)ZRT_ERR_SPAWN_FAILED;
    /* Fast-path check before touching the (possibly already left) scope. */
    if (__atomic_load_n(&scope->left, __ATOMIC_SEQ_CST) != 0) {
        return (int)ZRT_ERR_SPAWN_FAILED;
    }
    if (!zrt_thread_reserve()) return (int)ZRT_ERR_THREAD_LIMIT;

    args_copy = zrt_copy_args(args, args_size, &args_ok);
    if (!args_ok && args_size != 0u) {
        zrt_thread_release();
        return (int)ZRT_ERR_SPAWN_FAILED;
    }

    ctx = (zrt_task_ctx *)malloc(sizeof *ctx);
    if (ctx == NULL) {
        free(args_copy);
        zrt_thread_release();
        return (int)ZRT_ERR_SPAWN_FAILED;
    }
    ctx->scope = scope;
    ctx->fn = fn;
    ctx->args = args_copy;
    ctx->tid = __atomic_fetch_add(&zrt_next_tid, 1u, __ATOMIC_SEQ_CST);

    /* Create + append under the scope mutex so leave() can never miss a task. */
    pthread_mutex_lock(&scope->mu);
    if (__atomic_load_n(&scope->left, __ATOMIC_SEQ_CST) != 0) {
        pthread_mutex_unlock(&scope->mu);
        free(args_copy);
        free(ctx);
        zrt_thread_release();
        return (int)ZRT_ERR_SPAWN_FAILED;
    }
    if (scope->task_count == scope->task_cap) {
        new_cap = scope->task_cap == 0u ? 16u : scope->task_cap * 2u;
        {
            zrt_task_ctx **grown = (zrt_task_ctx **)realloc(scope->tasks,
                                                            new_cap * sizeof *grown);
            if (grown == NULL) {
                pthread_mutex_unlock(&scope->mu);
                free(args_copy);
                free(ctx);
                zrt_thread_release();
                return (int)ZRT_ERR_SPAWN_FAILED;
            }
            scope->tasks = grown;
            scope->task_cap = new_cap;
        }
    }
    if (zrt_thread_start(ctx, 0) != 0) {
        pthread_mutex_unlock(&scope->mu);
        free(args_copy);
        free(ctx);
        zrt_thread_release();
        return (int)ZRT_ERR_SPAWN_FAILED;
    }
    scope->tasks[scope->task_count] = ctx;
    scope->task_count += 1u;
    pthread_mutex_unlock(&scope->mu);
    return 0;
}

int zrt_detach_spawn(void *(*fn)(void *), void *args, size_t args_size) {
    zrt_task_ctx *ctx;
    void *args_copy;
    int args_ok;

    if (fn == NULL) return (int)ZRT_ERR_SPAWN_FAILED;
    if (!zrt_thread_reserve()) return (int)ZRT_ERR_THREAD_LIMIT;

    args_copy = zrt_copy_args(args, args_size, &args_ok);
    if (!args_ok && args_size != 0u) {
        zrt_thread_release();
        return (int)ZRT_ERR_SPAWN_FAILED;
    }

    ctx = (zrt_task_ctx *)malloc(sizeof *ctx);
    if (ctx == NULL) {
        free(args_copy);
        zrt_thread_release();
        return (int)ZRT_ERR_SPAWN_FAILED;
    }
    ctx->scope = NULL;
    ctx->fn = fn;
    ctx->args = args_copy;
    ctx->tid = __atomic_fetch_add(&zrt_next_tid, 1u, __ATOMIC_SEQ_CST);

    if (zrt_thread_start(ctx, 1) != 0) {
        free(args_copy);
        free(ctx);
        zrt_thread_release();
        return (int)ZRT_ERR_SPAWN_FAILED;
    }
    return 0;
}

/* ------------------------------------------------------------------------- */
/* Atomics (RFC-0009) — SeqCst                                               */
/* ------------------------------------------------------------------------- */

zrt_atomic_i32 zrt_atomic_i32_new(int32_t value) {
    return value;
}

int32_t zrt_atomic_i32_add(zrt_atomic_i32 *a, int32_t value) {
    return __atomic_fetch_add(a, value, __ATOMIC_SEQ_CST);
}

int32_t zrt_atomic_i32_sub(zrt_atomic_i32 *a, int32_t value) {
    return __atomic_fetch_sub(a, value, __ATOMIC_SEQ_CST);
}

int32_t zrt_atomic_i32_load(zrt_atomic_i32 *a) {
    return __atomic_load_n(a, __ATOMIC_SEQ_CST);
}

void zrt_atomic_i32_store(zrt_atomic_i32 *a, int32_t value) {
    __atomic_store_n(a, value, __ATOMIC_SEQ_CST);
}

int32_t zrt_atomic_i32_xchg(zrt_atomic_i32 *a, int32_t value) {
    return __atomic_exchange_n(a, value, __ATOMIC_SEQ_CST);
}

bool zrt_atomic_i32_cas(zrt_atomic_i32 *a, int32_t expected, int32_t desired) {
    return __atomic_compare_exchange_n(a, &expected, desired, false,
                                       __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST);
}

zrt_atomic_i64 zrt_atomic_i64_new(int64_t value) {
    return value;
}

int64_t zrt_atomic_i64_add(zrt_atomic_i64 *a, int64_t value) {
    return __atomic_fetch_add(a, value, __ATOMIC_SEQ_CST);
}

int64_t zrt_atomic_i64_sub(zrt_atomic_i64 *a, int64_t value) {
    return __atomic_fetch_sub(a, value, __ATOMIC_SEQ_CST);
}

int64_t zrt_atomic_i64_load(zrt_atomic_i64 *a) {
    return __atomic_load_n(a, __ATOMIC_SEQ_CST);
}

void zrt_atomic_i64_store(zrt_atomic_i64 *a, int64_t value) {
    __atomic_store_n(a, value, __ATOMIC_SEQ_CST);
}

int64_t zrt_atomic_i64_xchg(zrt_atomic_i64 *a, int64_t value) {
    return __atomic_exchange_n(a, value, __ATOMIC_SEQ_CST);
}

bool zrt_atomic_i64_cas(zrt_atomic_i64 *a, int64_t expected, int64_t desired) {
    return __atomic_compare_exchange_n(a, &expected, desired, false,
                                       __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST);
}

zrt_atomic_bool zrt_atomic_bool_new(bool value) {
    return value;
}

zrt_atomic_bool zrt_atomic_bool_add(zrt_atomic_bool *a, bool value) {
    bool prev = __atomic_load_n(a, __ATOMIC_SEQ_CST);
    bool want;
    do {
        want = (bool)(prev || value);
    } while (!__atomic_compare_exchange_n(a, &prev, want, false,
                                          __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST));
    return prev;
}

zrt_atomic_bool zrt_atomic_bool_sub(zrt_atomic_bool *a, bool value) {
    bool prev = __atomic_load_n(a, __ATOMIC_SEQ_CST);
    bool want;
    do {
        want = (bool)(prev && !value);
    } while (!__atomic_compare_exchange_n(a, &prev, want, false,
                                          __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST));
    return prev;
}

bool zrt_atomic_bool_load(zrt_atomic_bool *a) {
    return __atomic_load_n(a, __ATOMIC_SEQ_CST);
}

void zrt_atomic_bool_store(zrt_atomic_bool *a, bool value) {
    __atomic_store_n(a, value, __ATOMIC_SEQ_CST);
}

bool zrt_atomic_bool_xchg(zrt_atomic_bool *a, bool value) {
    return __atomic_exchange_n(a, value, __ATOMIC_SEQ_CST);
}

bool zrt_atomic_bool_cas(zrt_atomic_bool *a, bool expected, bool desired) {
    return __atomic_compare_exchange_n(a, &expected, desired, false,
                                       __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST);
}

/* ------------------------------------------------------------------------- */
/* Mutex / Condvar (RFC-0009) — integer opaque handles                       */
/* ------------------------------------------------------------------------- */

struct zrt_mutex {
    pthread_mutex_t h;
};

struct zrt_condvar {
    pthread_cond_t h;
};

static struct zrt_mutex *zrt_mutex_ptr(zrt_mutex_handle handle) {
    struct zrt_mutex *m = (struct zrt_mutex *)(uintptr_t)handle;
    if (m == NULL) zrt_panic(zrt_cstr("invalid mutex handle"));
    return m;
}

static struct zrt_condvar *zrt_condvar_ptr(zrt_condvar_handle handle) {
    struct zrt_condvar *c = (struct zrt_condvar *)(uintptr_t)handle;
    if (c == NULL) zrt_panic(zrt_cstr("invalid condvar handle"));
    return c;
}

zrt_mutex_handle zrt_mutex_new(void) {
    struct zrt_mutex *m = (struct zrt_mutex *)malloc(sizeof *m);
    if (m == NULL) return 0u;
    if (pthread_mutex_init(&m->h, NULL) != 0) {
        free(m);
        return 0u;
    }
    return (zrt_mutex_handle)(uintptr_t)m;
}

zrt_mutex_handle zrt_mutex_init(void) {
    return zrt_mutex_new();
}

void zrt_mutex_destroy(zrt_mutex_handle handle) {
    struct zrt_mutex *m = (struct zrt_mutex *)(uintptr_t)handle;
    if (m == NULL) return;
    (void)pthread_mutex_destroy(&m->h);
    free(m);
}

void zrt_mutex_lock(zrt_mutex_handle handle) {
    (void)pthread_mutex_lock(&zrt_mutex_ptr(handle)->h);
}

bool zrt_mutex_try_lock(zrt_mutex_handle handle) {
    return pthread_mutex_trylock(&zrt_mutex_ptr(handle)->h) == 0;
}

void zrt_mutex_unlock(zrt_mutex_handle handle) {
    (void)pthread_mutex_unlock(&zrt_mutex_ptr(handle)->h);
}

zrt_condvar_handle zrt_condvar_new(void) {
    struct zrt_condvar *c = (struct zrt_condvar *)malloc(sizeof *c);
    if (c == NULL) return 0u;
    if (pthread_cond_init(&c->h, NULL) != 0) {
        free(c);
        return 0u;
    }
    return (zrt_condvar_handle)(uintptr_t)c;
}

zrt_condvar_handle zrt_condvar_init(void) {
    return zrt_condvar_new();
}

void zrt_condvar_destroy(zrt_condvar_handle handle) {
    struct zrt_condvar *c = (struct zrt_condvar *)(uintptr_t)handle;
    if (c == NULL) return;
    (void)pthread_cond_destroy(&c->h);
    free(c);
}

void zrt_condvar_wait(zrt_condvar_handle cond, zrt_mutex_handle mutex) {
    struct zrt_condvar *c = zrt_condvar_ptr(cond);
    struct zrt_mutex *m = zrt_mutex_ptr(mutex);
    (void)pthread_cond_wait(&c->h, &m->h);
}

void zrt_condvar_signal(zrt_condvar_handle handle) {
    (void)pthread_cond_signal(&zrt_condvar_ptr(handle)->h);
}

void zrt_condvar_broadcast(zrt_condvar_handle handle) {
    (void)pthread_cond_broadcast(&zrt_condvar_ptr(handle)->h);
}

/* ------------------------------------------------------------------------- */
/* Bounded channels + monotonic time (RFC-0010, M2-9b)                       */
/*                                                                           */
/* Carrier: bounded ring buffer + one mutex + not_empty/not_full condvars.   */
/* Blocking operations wait in 10 ms timed slices and poll the TLS scope      */
/* cancellation flag, so cancellation is observed within ~10 ms without any   */
/* extra wakeup plumbing. The runtime never drops an element due to cancel-   */
/* lation: an operation that can complete immediately completes first.        */
/* ------------------------------------------------------------------------- */

struct zrt_chan {
    pthread_mutex_t mu;      /* protects everything below */
    pthread_cond_t not_empty; /* signalled on push, broadcast on close */
    pthread_cond_t not_full;  /* signalled on pop,  broadcast on close */
    uint8_t *buf;             /* cap * elem_size ring buffer */
    size_t elem_size;
    size_t cap;
    size_t head;              /* index of the oldest element */
    size_t len;               /* number of buffered elements */
    int closed;               /* guarded by mu */
    int monotonic_cond;       /* condvars use CLOCK_MONOTONIC when 1 */
};

static struct zrt_chan *zrt_chan_ptr(uint64_t handle) {
    return (struct zrt_chan *)(uintptr_t)handle;
}

static void zrt_chan_push_locked(struct zrt_chan *c, const uint8_t *elem) {
    size_t tail = c->head + c->len;
    if (tail >= c->cap) tail -= c->cap;
    memcpy(c->buf + tail * c->elem_size, elem, c->elem_size);
    c->len += 1u;
}

static void zrt_chan_pop_locked(struct zrt_chan *c, uint8_t *out) {
    memcpy(out, c->buf + c->head * c->elem_size, c->elem_size);
    c->head += 1u;
    if (c->head == c->cap) c->head = 0u;
    c->len -= 1u;
}

/* Absolute deadline for one blocking slice; caller holds c->mu. */
static void zrt_chan_deadline(struct zrt_chan *c, struct timespec *ts) {
    clockid_t clock_id = c->monotonic_cond ? CLOCK_MONOTONIC : CLOCK_REALTIME;
    if (clock_gettime(clock_id, ts) != 0) {
        ts->tv_sec = 0;
        ts->tv_nsec = 0;
    }
    ts->tv_nsec += (long)ZRT_CHAN_CANCEL_SLICE_NS;
    if (ts->tv_nsec >= 1000000000L) {
        ts->tv_nsec -= 1000000000L;
        ts->tv_sec += 1;
    }
}

/* Wait one 10 ms slice on `cv` (caller holds c->mu) and report cancellation:
 * returns the cancellation error code, or 0 when the scope is still live. */
static int zrt_chan_wait_slice_locked(struct zrt_chan *c, pthread_cond_t *cv) {
    struct timespec ts;
    zrt_chan_deadline(c, &ts);
    (void)pthread_cond_timedwait(cv, &c->mu, &ts);
    return zrt_check_cancelled();
}

uint64_t zrt_chan_new(size_t elem_size, size_t cap) {
    struct zrt_chan *c;
    uint8_t *buf;
    pthread_condattr_t ca;
    int ca_ok = 0;
    int mu_ok = 0;
    int ne_ok = 0;

    if (elem_size == 0u || cap == 0u || cap > ZRT_CHAN_MAX_CAP) return 0u;
    if (cap > (size_t)-1 / elem_size) return 0u; /* cap * elem_size overflow */
    buf = (uint8_t *)malloc(cap * elem_size);
    if (buf == NULL) return 0u;
    c = (struct zrt_chan *)calloc(1u, sizeof *c);
    if (c == NULL) {
        free(buf);
        return 0u;
    }
    if (pthread_mutex_init(&c->mu, NULL) != 0) {
        free(buf);
        free(c);
        return 0u;
    }
    mu_ok = 1;
    if (pthread_condattr_init(&ca) == 0) {
        ca_ok = 1;
        if (pthread_condattr_setclock(&ca, CLOCK_MONOTONIC) == 0) {
            c->monotonic_cond = 1;
        }
    }
    if (pthread_cond_init(&c->not_empty, ca_ok ? &ca : NULL) != 0) goto fail;
    ne_ok = 1;
    if (pthread_cond_init(&c->not_full, ca_ok ? &ca : NULL) != 0) goto fail;
    if (ca_ok) {
        (void)pthread_condattr_destroy(&ca);
        ca_ok = 0;
    }
    c->buf = buf;
    c->elem_size = elem_size;
    c->cap = cap;
    return (uint64_t)(uintptr_t)c;

fail:
    if (ca_ok) (void)pthread_condattr_destroy(&ca);
    if (ne_ok) (void)pthread_cond_destroy(&c->not_empty);
    if (mu_ok) (void)pthread_mutex_destroy(&c->mu);
    free(buf);
    free(c);
    return 0u;
}

void zrt_chan_free(uint64_t chan) {
    struct zrt_chan *c = zrt_chan_ptr(chan);
    if (c == NULL) return;
    /* Caller contract: no thread may be using or blocked on this channel. */
    (void)pthread_mutex_destroy(&c->mu);
    (void)pthread_cond_destroy(&c->not_empty);
    (void)pthread_cond_destroy(&c->not_full);
    free(c->buf);
    free(c);
}

void zrt_chan_close(uint64_t chan) {
    struct zrt_chan *c = zrt_chan_ptr(chan);
    if (c == NULL) return;
    pthread_mutex_lock(&c->mu);
    if (!c->closed) {
        c->closed = 1;
        (void)pthread_cond_broadcast(&c->not_empty);
        (void)pthread_cond_broadcast(&c->not_full);
    }
    pthread_mutex_unlock(&c->mu);
}

int zrt_chan_send(uint64_t chan, uint8_t *elem) {
    struct zrt_chan *c = zrt_chan_ptr(chan);
    int cancel;
    if (c == NULL || elem == NULL) return (int)ZRT_ERR_CHAN_INVALID;
    pthread_mutex_lock(&c->mu);
    for (;;) {
        if (c->closed) {
            pthread_mutex_unlock(&c->mu);
            return (int)ZRT_ERR_CHAN_CLOSED;
        }
        if (c->len < c->cap) { /* space available: complete before checking cancel */
            zrt_chan_push_locked(c, elem);
            (void)pthread_cond_signal(&c->not_empty);
            pthread_mutex_unlock(&c->mu);
            return 0;
        }
        cancel = zrt_chan_wait_slice_locked(c, &c->not_full);
        if (cancel != 0) {
            pthread_mutex_unlock(&c->mu);
            return cancel;
        }
    }
}

int zrt_chan_recv(uint64_t chan, uint8_t *out) {
    struct zrt_chan *c = zrt_chan_ptr(chan);
    int cancel;
    if (c == NULL || out == NULL) return (int)ZRT_ERR_CHAN_INVALID;
    pthread_mutex_lock(&c->mu);
    for (;;) {
        if (c->len > 0u) { /* drain buffered elements before reporting CLOSED */
            zrt_chan_pop_locked(c, out);
            (void)pthread_cond_signal(&c->not_full);
            pthread_mutex_unlock(&c->mu);
            return 0;
        }
        if (c->closed) {
            pthread_mutex_unlock(&c->mu);
            return (int)ZRT_ERR_CHAN_CLOSED;
        }
        cancel = zrt_chan_wait_slice_locked(c, &c->not_empty);
        if (cancel != 0) {
            pthread_mutex_unlock(&c->mu);
            return cancel;
        }
    }
}

int zrt_chan_try_send(uint64_t chan, uint8_t *elem) {
    struct zrt_chan *c = zrt_chan_ptr(chan);
    if (c == NULL || elem == NULL) return (int)ZRT_ERR_CHAN_INVALID;
    pthread_mutex_lock(&c->mu);
    if (c->closed) {
        pthread_mutex_unlock(&c->mu);
        return (int)ZRT_ERR_CHAN_CLOSED;
    }
    if (c->len >= c->cap) {
        pthread_mutex_unlock(&c->mu);
        return (int)ZRT_ERR_WOULD_BLOCK;
    }
    zrt_chan_push_locked(c, elem);
    (void)pthread_cond_signal(&c->not_empty);
    pthread_mutex_unlock(&c->mu);
    return 0;
}

int zrt_chan_try_recv(uint64_t chan, uint8_t *out) {
    struct zrt_chan *c = zrt_chan_ptr(chan);
    if (c == NULL || out == NULL) return (int)ZRT_ERR_CHAN_INVALID;
    pthread_mutex_lock(&c->mu);
    if (c->len > 0u) {
        zrt_chan_pop_locked(c, out);
        (void)pthread_cond_signal(&c->not_full);
        pthread_mutex_unlock(&c->mu);
        return 0;
    }
    if (c->closed) {
        pthread_mutex_unlock(&c->mu);
        return (int)ZRT_ERR_CHAN_CLOSED;
    }
    pthread_mutex_unlock(&c->mu);
    return (int)ZRT_ERR_WOULD_BLOCK;
}

size_t zrt_chan_len(uint64_t chan) {
    struct zrt_chan *c = zrt_chan_ptr(chan);
    size_t n;
    if (c == NULL) return 0u;
    pthread_mutex_lock(&c->mu);
    n = c->len;
    pthread_mutex_unlock(&c->mu);
    return n;
}

size_t zrt_chan_capacity(uint64_t chan) {
    struct zrt_chan *c = zrt_chan_ptr(chan);
    if (c == NULL) return 0u;
    return c->cap; /* immutable after creation */
}

/* Channel state for select2, without holding two channel locks at once:
 *   0 = buffered data available, 1 = closed and drained, -1 = open and empty. */
static int zrt_chan_state(uint64_t chan) {
    struct zrt_chan *c = zrt_chan_ptr(chan);
    int state;
    if (c == NULL) return -1;
    pthread_mutex_lock(&c->mu);
    if (c->len > 0u) {
        state = 0;
    } else if (c->closed) {
        state = 1;
    } else {
        state = -1;
    }
    pthread_mutex_unlock(&c->mu);
    return state;
}

int zrt_chan_select2(uint64_t a, uint64_t b) {
    struct zrt_chan *ca = zrt_chan_ptr(a);
    struct zrt_chan *cb = zrt_chan_ptr(b);
    int cancel;
    if (ca == NULL || cb == NULL) return (int)ZRT_ERR_CHAN_INVALID;
    for (;;) {
        if (zrt_chan_state(a) == 0) return 0; /* a priority */
        if (zrt_chan_state(b) == 0) return 1;
        if (zrt_chan_state(a) == 1) return (int)ZRT_ERR_CHAN_CLOSED;
        if (zrt_chan_state(b) == 1) return (int)ZRT_ERR_CHAN_CLOSED;
        cancel = zrt_check_cancelled();
        if (cancel != 0) return cancel;
        /* 10 ms slice on a's not_empty: a send/close wakes us immediately,
         * b is re-checked at least once per slice. */
        pthread_mutex_lock(&ca->mu);
        if (ca->len == 0u && !ca->closed) {
            (void)zrt_chan_wait_slice_locked(ca, &ca->not_empty);
        }
        pthread_mutex_unlock(&ca->mu);
    }
}

/* ------------------------------------------------------------------------- */
/* Monotonic clock helpers (RFC-0010)                                        */
/* ------------------------------------------------------------------------- */

uint64_t zrt_now_ns(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0u;
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

void zrt_sleep_ns(uint64_t ns) {
    struct timespec req;
    if (ns == 0u) return;
    req.tv_sec = (time_t)(ns / 1000000000ull);
    req.tv_nsec = (long)(ns % 1000000000ull);
    while (nanosleep(&req, &req) != 0) {
        if (errno != EINTR) return;
    }
}
