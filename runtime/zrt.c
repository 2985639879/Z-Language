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

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/eventfd.h>
#include <sys/random.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <pwd.h>
#include <sys/time.h>
#include <sys/uio.h>
#include <time.h>
#include <unistd.h>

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

/* M3-4 (§9.4) allocation accounting. Relaxed atomics: cheap on the allocation
 * fast path, safe to sample from other threads. Counters are allocation volume
 * (free is not subtracted), see zrt.h. */
static uint64_t zrt_alloc_count_v;
static uint64_t zrt_alloc_bytes_v;

void *zrt_alloc(size_t n) {
    size_t size = zrt_round_up(n);
    void *p;
    if (size == 0) size = ZRT_ALIGN;
#if defined(_WIN32)
    p = _aligned_malloc(size, ZRT_ALIGN);
#else
    p = aligned_alloc(ZRT_ALIGN, size);
#endif
    if (p != NULL) {
        (void)__atomic_add_fetch(&zrt_alloc_count_v, 1u, __ATOMIC_RELAXED);
        (void)__atomic_add_fetch(&zrt_alloc_bytes_v, (uint64_t)size, __ATOMIC_RELAXED);
    }
    return p;
}

uint64_t zrt_alloc_count(void) {
    return __atomic_load_n(&zrt_alloc_count_v, __ATOMIC_RELAXED);
}

uint64_t zrt_alloc_bytes(void) {
    return __atomic_load_n(&zrt_alloc_bytes_v, __ATOMIC_RELAXED);
}

void zrt_alloc_reset(void) {
    __atomic_store_n(&zrt_alloc_count_v, 0u, __ATOMIC_RELAXED);
    __atomic_store_n(&zrt_alloc_bytes_v, 0u, __ATOMIC_RELAXED);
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
    if (code == ZRT_ERR_HTTP_INVALID) return "HttpInvalid";
    if (code == ZRT_ERR_HTTP_ADDR) return "HttpAddr";
    if (code == ZRT_ERR_HTTP_START) return "HttpStart";
    if (code == ZRT_ERR_HTTP_STOPPED) return "HttpStopped";
    if (code == ZRT_ERR_HTTP_BACKPRESSURE) return "HttpBackpressure";
    if (code == (uint32_t)ZRT_ERR_FILE_NOTFOUND) return "FileNotFound";
    if (code == (uint32_t)ZRT_ERR_FILE_DENIED) return "FileDenied";
    if (code == (uint32_t)ZRT_ERR_FILE_IO) return "FileIo";
    if (code == (uint32_t)ZRT_ERR_FILE_TOOBIG) return "FileTooBig";
    if (code == (uint32_t)ZRT_ERR_FILE_INVALID) return "FileInvalid";
    if (code == (uint32_t)ZRT_ERR_NET_RESOLVE) return "NetResolve";
    if (code == (uint32_t)ZRT_ERR_NET_CONNECT) return "NetConnect";
    if (code == (uint32_t)ZRT_ERR_NET_IO) return "NetIo";
    if (code == (uint32_t)ZRT_ERR_NET_INVALID) return "NetInvalid";
    if (code == (uint32_t)ZRT_ERR_NET_LISTEN) return "NetListen";
    if (code == (uint32_t)ZRT_ERR_NET_TIMEOUT) return "NetTimeout";
    if (code == (uint32_t)ZRT_ERR_RAND_IO) return "RandIo";
    if (code == (uint32_t)ZRT_ERR_RAND_INVALID) return "RandInvalid";
    if (code == (uint32_t)ZRT_ERR_WS_PROTOCOL) return "WsProtocol";
    if (code == (uint32_t)ZRT_ERR_WS_TOOBIG) return "WsTooBig";
    if (code == (uint32_t)ZRT_ERR_WS_IO) return "WsIo";
    if (code == (uint32_t)ZRT_ERR_WS_CLOSED) return "WsClosed";
    if (code == (uint32_t)ZRT_ERR_UI_OPEN) return "UiOpen";
    if (code == (uint32_t)ZRT_ERR_UI_SIZE) return "UiSize";
    if (code == (uint32_t)ZRT_ERR_UI_HANDLE) return "UiHandle";
    if (code == (uint32_t)ZRT_ERR_UI_EVENT) return "UiEvent";
    if (code == (uint32_t)ZRT_ERR_UI_IO) return "UiIo";
    if (code == (uint32_t)ZRT_ERR_UI_X11) return "UiX11";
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
    if (strcmp(name, "HttpInvalid") == 0) return ZRT_ERR_HTTP_INVALID;
    if (strcmp(name, "HttpAddr") == 0) return ZRT_ERR_HTTP_ADDR;
    if (strcmp(name, "HttpStart") == 0) return ZRT_ERR_HTTP_START;
    if (strcmp(name, "HttpStopped") == 0) return ZRT_ERR_HTTP_STOPPED;
    if (strcmp(name, "HttpBackpressure") == 0) return ZRT_ERR_HTTP_BACKPRESSURE;
    if (strcmp(name, "FileNotFound") == 0) return (uint32_t)ZRT_ERR_FILE_NOTFOUND;
    if (strcmp(name, "FileDenied") == 0) return (uint32_t)ZRT_ERR_FILE_DENIED;
    if (strcmp(name, "FileIo") == 0) return (uint32_t)ZRT_ERR_FILE_IO;
    if (strcmp(name, "FileTooBig") == 0) return (uint32_t)ZRT_ERR_FILE_TOOBIG;
    if (strcmp(name, "FileInvalid") == 0) return (uint32_t)ZRT_ERR_FILE_INVALID;
    if (strcmp(name, "NetResolve") == 0) return (uint32_t)ZRT_ERR_NET_RESOLVE;
    if (strcmp(name, "NetConnect") == 0) return (uint32_t)ZRT_ERR_NET_CONNECT;
    if (strcmp(name, "NetIo") == 0) return (uint32_t)ZRT_ERR_NET_IO;
    if (strcmp(name, "NetInvalid") == 0) return (uint32_t)ZRT_ERR_NET_INVALID;
    if (strcmp(name, "NetListen") == 0) return (uint32_t)ZRT_ERR_NET_LISTEN;
    if (strcmp(name, "NetTimeout") == 0) return (uint32_t)ZRT_ERR_NET_TIMEOUT;
    if (strcmp(name, "RandIo") == 0) return (uint32_t)ZRT_ERR_RAND_IO;
    if (strcmp(name, "RandInvalid") == 0) return (uint32_t)ZRT_ERR_RAND_INVALID;
    if (strcmp(name, "WsProtocol") == 0) return (uint32_t)ZRT_ERR_WS_PROTOCOL;
    if (strcmp(name, "WsTooBig") == 0) return (uint32_t)ZRT_ERR_WS_TOOBIG;
    if (strcmp(name, "WsIo") == 0) return (uint32_t)ZRT_ERR_WS_IO;
    if (strcmp(name, "WsClosed") == 0) return (uint32_t)ZRT_ERR_WS_CLOSED;
    if (strcmp(name, "UiOpen") == 0) return (uint32_t)ZRT_ERR_UI_OPEN;
    if (strcmp(name, "UiSize") == 0) return (uint32_t)ZRT_ERR_UI_SIZE;
    if (strcmp(name, "UiHandle") == 0) return (uint32_t)ZRT_ERR_UI_HANDLE;
    if (strcmp(name, "UiEvent") == 0) return (uint32_t)ZRT_ERR_UI_EVENT;
    if (strcmp(name, "UiIo") == 0) return (uint32_t)ZRT_ERR_UI_IO;
    if (strcmp(name, "UiX11") == 0) return (uint32_t)ZRT_ERR_UI_X11;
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


/* ------------------------------------------------------------------------- */
/* HTTP/1.1 server (RFC-0011, M2-10)                                         */
/*                                                                           */
/* Bounded worker pool: the thread calling zrt_http_server_run() runs the    */
/* accept loop (poll + 100 ms stop/cancel checks) and `workers` threads take  */
/* accepted connections from a bounded queue. No thread per connection.       */
/* ------------------------------------------------------------------------- */

#define ZRT_HTTP_MAX_LINE 8192u
#define ZRT_HTTP_MAX_HEADER 8192u
#define ZRT_HTTP_MAX_HEADERS_TOTAL 32768u
#define ZRT_HTTP_MAX_HEADERS 100u
#define ZRT_HTTP_MAX_BODY (1024u * 1024u)
#define ZRT_HTTP_READ_BUF 16384u
#define ZRT_HTTP_HDR_BUF (ZRT_HTTP_MAX_HEADERS_TOTAL + 4096u)
#define ZRT_HTTP_RECV_TIMEOUT_SEC 5
#define ZRT_HTTP_MAX_KEEPALIVE_REQUESTS 100u
#define ZRT_HTTP_MAX_RES_HEADERS 32u
#define ZRT_HTTP_RES_HDR_STORE 8192u
#define ZRT_HTTP_MAX_RES_BODY (8u * 1024u * 1024u)
#define ZRT_HTTP_WORKERS_DEFAULT 4u
#define ZRT_HTTP_WORKERS_MAX 64u
#define ZRT_HTTP_QUEUE_DEFAULT 64u
#define ZRT_HTTP_QUEUE_MAX 4096u
#define ZRT_HTTP_ACCEPT_POLL_MS 100
/* M3-3 parameters (env overrides are read in zrt_http_server_new). */
#define ZRT_HTTP_MAX_CONNS_DEFAULT 65536  /* M3-13: supports 10k live conns */
#define ZRT_HTTP_MAX_CONNS_MAX 1048576      /* ZRT_HTTP_MAX_CONNS clamp upper */
#define ZRT_HTTP_BACKLOG 8192u              /* listen(2) backlog (kernel caps at somaxconn) */
#define ZRT_HTTP_IDLE_MS_DEFAULT 5000
#define ZRT_HTTP_PENDING_MAX ((size_t)8u * 1024u * 1024u) /* per-conn out queue */
#define ZRT_HTTP_ENV_IDLE_MIN_MS 100
#define ZRT_HTTP_ENV_IDLE_MAX_MS 600000
#define ZRT_HTTP_MAX_REACTORS 8u  /* M3-5: ZRT_HTTP_REACTORS clamp */
#define ZRT_HTTP_BOUND_ADDR_CAP 64u

/* SIGINT/SIGTERM: async-signal-safe flag only; run() polls it. */
static volatile sig_atomic_t zrt_http_signal_stop_flag;
static pthread_once_t zrt_http_signal_once = PTHREAD_ONCE_INIT;

static void zrt_http_signal_handler(int sig) {
    (void)sig;
    zrt_http_signal_stop_flag = 1;
}

static void zrt_http_install_signals(void) {
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = zrt_http_signal_handler;
    (void)sigemptyset(&sa.sa_mask);
    (void)sigaction(SIGINT, &sa, NULL);
    (void)sigaction(SIGTERM, &sa, NULL);
}

typedef struct zrt_http_header {
    const uint8_t *name;
    size_t name_len;
    const uint8_t *value;
    size_t value_len;
} zrt_http_header;

typedef struct zrt_http_res_header {
    const uint8_t *name;
    size_t name_len;
    const uint8_t *value;
    size_t value_len;
} zrt_http_res_hdr;

struct zrt_http_request;
struct zrt_http_response;
struct zrt_http_server;
typedef struct zrt_http_ep_conn zrt_http_ep_conn;
typedef struct zrt_http_ep_req zrt_http_ep_req;

typedef struct zrt_http_request {
    const uint8_t *method;
    size_t method_len;
    const uint8_t *path;
    size_t path_len;
    const uint8_t *query;
    size_t query_len;
    int version; /* 11 or 10 */
    int keep_alive;
    int is_head;
    uint64_t ctx; /* per-request user context (std.Router params) */
    zrt_http_header headers[ZRT_HTTP_MAX_HEADERS];
    size_t header_count;
    const uint8_t *body;
    size_t body_len;
    struct zrt_http_response *response; /* set by the connection loop */
    int64_t fd;                          /* raw connection fd (WS upgrade) */
    int conn_taken;                      /* fd ownership moved to the handler */
    struct zrt_http_server *srv;         /* M3-2: epoll server (NULL = legacy) */
    zrt_http_ep_conn *ep_conn;           /* M3-2: reactor connection (NULL = legacy) */
} zrt_http_request;

typedef struct zrt_http_response {
    int status;
    zrt_http_res_hdr headers[ZRT_HTTP_MAX_RES_HEADERS];
    size_t header_count;
    uint8_t hdr_store[ZRT_HTTP_RES_HDR_STORE];
    size_t hdr_used;
    int overflow;
    uint8_t *body;
    size_t body_len;
    size_t body_cap;
    struct zrt_http_request *request; /* set by the connection loop */
    int upgrade_ws;                    /* zrt_http_res_upgrade_ws() was called */
    int streaming;                     /* zrt_http_res_stream_begin() was called */
} zrt_http_response;

typedef struct zrt_http_conn {
    int fd;
    uint8_t *rbuf;
    size_t rcap;
    size_t rpos;
    size_t rlen;
    uint8_t *hdr_buf;
    size_t hdr_cap;
    size_t hdr_used;
    uint8_t *body_buf;
    size_t body_cap;
    uint8_t start_line[ZRT_HTTP_MAX_LINE + 2u]; /* request line (kept for the handler) */
    uint8_t line[ZRT_HTTP_MAX_LINE + 2u];       /* scratch line for header parsing */
} zrt_http_conn;

struct zrt_http_server;

/* M3-5: one epoll reactor instance. Reactor 0 runs on the zrt_http_server_run()
 * caller thread; reactors 1..N-1 run on their own threads. Each reactor owns
 * its epoll set, wake eventfd and connection list; the request queue and worker
 * pool are shared (see the epoll section). */
typedef struct zrt_http_reactor {
    struct zrt_http_server *srv;
    size_t index;
    int epoll_fd;
    int wake_fd;
    pthread_t thread;
    zrt_http_ep_conn *conns;
    zrt_http_ep_conn *done;
    size_t conn_count;
} zrt_http_reactor;

struct zrt_http_server {
    int listen_fd;
    int bound_port;
    char bound_addr[ZRT_HTTP_BOUND_ADDR_CAP];
    size_t bound_len;
    pthread_mutex_t mu;
    pthread_cond_t cond; /* queue non-empty / stop */
    int stop;            /* atomic flag */
    int running;         /* atomic flag */
    int queue_cap;
    int queue_len;
    int queue_head;
    int *queue;
    size_t workers;
    size_t nthreads;
    pthread_t *threads;
    zrt_http_handler handler;
    uint8_t *user;
    uint64_t requests; /* atomic */
    uint64_t errors;   /* atomic */
    /* M3-2/M3-5 epoll reactor state (used only when epoll_mode is set). */
    int epoll_mode;
    pthread_mutex_t ep_mu;   /* done lists + request queue */
    pthread_cond_t ep_cond;  /* request queue non-empty / stop */
    int ep_mu_ok;
    int ep_cond_ok;
    zrt_http_reactor reactors[ZRT_HTTP_MAX_REACTORS];
    size_t nreactors; /* ZRT_HTTP_REACTORS, 1..8 (env, default 1) */
    zrt_http_ep_req **ep_queue;
    int ep_queue_cap;
    int ep_queue_len;
    int ep_queue_head;
    size_t ep_workers;
    /* M3-3 parameters (env > new_server arguments > defaults). */
    int max_conns; /* ZRT_HTTP_MAX_CONNS, default 4096 */
    int idle_ms;   /* ZRT_HTTP_IDLE_MS, default 5000 */
    /* M3-5 stats (relaxed atomics, advisory snapshots). */
    uint64_t accepted;      /* connections accepted */
    uint64_t closed;        /* connections closed */
    uint64_t live_conns;    /* currently live connections */
    uint64_t queue_rejects; /* 503s from a full request queue */
};

/* ------------------------------------------------------------------------- */
/* Small helpers                                                             */
/* ------------------------------------------------------------------------- */

static int zrt_http_ascii_lower(int ch) {
    if (ch >= 'A' && ch <= 'Z') return ch + ('a' - 'A');
    return ch;
}

static int zrt_http_ieq(const uint8_t *a, size_t an, const char *b) {
    size_t i;
    size_t bn = strlen(b);
    if (an != bn) return 0;
    for (i = 0; i < an; i++) {
        if (zrt_http_ascii_lower((int)a[i]) != zrt_http_ascii_lower((int)(unsigned char)b[i])) {
            return 0;
        }
    }
    return 1;
}

static int zrt_http_ieq_bytes(const uint8_t *a, size_t an, const uint8_t *b, size_t bn) {
    size_t i;
    if (an != bn) return 0;
    for (i = 0; i < an; i++) {
        if (zrt_http_ascii_lower((int)a[i]) != zrt_http_ascii_lower((int)b[i])) return 0;
    }
    return 1;
}

static int zrt_http_icontains(const uint8_t *hay, size_t hn, const char *needle) {
    size_t nl = strlen(needle);
    size_t i;
    if (nl == 0 || hn < nl) return 0;
    for (i = 0; i + nl <= hn; i++) {
        size_t j;
        int ok = 1;
        for (j = 0; j < nl; j++) {
            if (zrt_http_ascii_lower((int)hay[i + j]) !=
                zrt_http_ascii_lower((int)(unsigned char)needle[j])) {
                ok = 0;
                break;
            }
        }
        if (ok) return 1;
    }
    return 0;
}

static int zrt_http_is_token_char(uint8_t ch) {
    if ((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9')) {
        return 1;
    }
    switch (ch) {
        case '!': case '#': case '$': case '%': case '&': case '\'': case '*':
        case '+': case '-': case '.': case '^': case '_': case '`': case '|':
        case '~':
            return 1;
        default:
            return 0;
    }
}

static int zrt_http_parse_dec(const uint8_t *p, size_t n, size_t *out) {
    size_t v = 0;
    size_t i;
    if (n == 0 || out == NULL) return 0;
    for (i = 0; i < n; i++) {
        size_t d;
        if (p[i] < '0' || p[i] > '9') return 0;
        d = (size_t)(p[i] - '0');
        if (v > ((size_t)-1 - d) / 10u) return 0;
        v = v * 10u + d;
    }
    *out = v;
    return 1;
}

static int zrt_http_hex_val(uint8_t ch) {
    if (ch >= '0' && ch <= '9') return (int)(ch - '0');
    if (ch >= 'a' && ch <= 'f') return (int)(ch - 'a') + 10;
    if (ch >= 'A' && ch <= 'F') return (int)(ch - 'A') + 10;
    return -1;
}

static int zrt_http_parse_hex(const uint8_t *p, size_t n, size_t *out) {
    size_t v = 0;
    size_t i;
    if (n == 0 || out == NULL) return 0;
    for (i = 0; i < n; i++) {
        int d = zrt_http_hex_val(p[i]);
        if (d < 0) return 0;
        if (v > ((size_t)-1 - (size_t)d) / 16u) return 0;
        v = v * 16u + (size_t)d;
    }
    *out = v;
    return 1;
}

static int zrt_http_send_all(int fd, const void *data, size_t len) {
    const uint8_t *p = (const uint8_t *)data;
    while (len > 0) {
        ssize_t n = send(fd, p, len, MSG_NOSIGNAL);
        if (n < 0) {
            if (errno == EINTR) continue;
            return 0;
        }
        if (n == 0) return 0;
        p += (size_t)n;
        len -= (size_t)n;
    }
    return 1;
}

static void zrt_http_set_socket_timeouts(int fd) {
    struct timeval tv;
    int one = 1;
    tv.tv_sec = ZRT_HTTP_RECV_TIMEOUT_SEC;
    tv.tv_usec = 0;
    (void)setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    (void)setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
    /* Nagle + the client's delayed ACK would add ~40 ms per keep-alive
     * response if the header and body went out in separate small writes. */
    (void)setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
}

/* Scatter/gather send that keeps a whole response (header + body, or a
 * chunked frame) in one TCP burst. Returns 1 on success. */
static int zrt_http_sendv_all(int fd, struct iovec *iov, int iovcnt) {
    while (iovcnt > 0) {
        struct msghdr msg;
        ssize_t n;
        size_t left;
        memset(&msg, 0, sizeof msg);
        msg.msg_iov = iov;
        msg.msg_iovlen = (size_t)iovcnt;
        n = sendmsg(fd, &msg, MSG_NOSIGNAL);
        if (n < 0) {
            if (errno == EINTR) continue;
            return 0;
        }
        if (n == 0) return 0;
        left = (size_t)n;
        while (iovcnt > 0 && left >= iov[0].iov_len) {
            left -= iov[0].iov_len;
            iov += 1;
            iovcnt -= 1;
        }
        if (iovcnt > 0 && left > 0u) {
            iov[0].iov_base = (uint8_t *)iov[0].iov_base + left;
            iov[0].iov_len -= left;
        }
    }
    return 1;
}

static const char *zrt_http_reason(int code) {
    switch (code) {
        case 200: return "OK";
        case 201: return "Created";
        case 202: return "Accepted";
        case 204: return "No Content";
        case 301: return "Moved Permanently";
        case 302: return "Found";
        case 304: return "Not Modified";
        case 400: return "Bad Request";
        case 401: return "Unauthorized";
        case 403: return "Forbidden";
        case 404: return "Not Found";
        case 405: return "Method Not Allowed";
        case 408: return "Request Timeout";
        case 409: return "Conflict";
        case 413: return "Payload Too Large";
        case 415: return "Unsupported Media Type";
        case 429: return "Too Many Requests";
        case 431: return "Request Header Fields Too Large";
        case 500: return "Internal Server Error";
        case 501: return "Not Implemented";
        case 503: return "Service Unavailable";
        default: return "Status";
    }
}

static void zrt_http_date(char *buf, size_t cap) {
    time_t now = time(NULL);
    struct tm tmv;
    if (buf == NULL || cap == 0u) return;
    if (gmtime_r(&now, &tmv) == NULL) {
        (void)snprintf(buf, cap, "Thu, 01 Jan 1970 00:00:00 GMT");
        return;
    }
    if (strftime(buf, cap, "%a, %d %b %Y %H:%M:%S GMT", &tmv) == 0u) {
        (void)snprintf(buf, cap, "Thu, 01 Jan 1970 00:00:00 GMT");
    }
}

static int zrt_http_stop_requested(struct zrt_http_server *srv) {
    if (__atomic_load_n(&srv->stop, __ATOMIC_SEQ_CST) != 0) return 1;
    return zrt_http_signal_stop_flag != 0 ? 1 : 0;
}

/* ------------------------------------------------------------------------- */
/* Server lifecycle                                                          */
/* ------------------------------------------------------------------------- */

/* Small environment-int helper for the HTTP server parameters (M3-3).
 * Returns `dflt` for unset/empty/invalid values; otherwise the parsed value
 * clamped to [lo, hi]. */
static int zrt_http_env_int(const char *name, int dflt, int lo, int hi) {
    const char *raw = getenv(name);
    char *end = NULL;
    long v;
    if (raw == NULL || raw[0] == '\0') return dflt;
    errno = 0;
    v = strtol(raw, &end, 10);
    if (errno != 0 || end == raw || *end != '\0') return dflt;
    if (v < (long)lo) v = lo;
    if (v > (long)hi) v = hi;
    return (int)v;
}

uint64_t zrt_http_server_new(zstr addr, size_t workers, size_t queue_cap) {
    struct zrt_http_server *srv;
    struct addrinfo hints;
    struct addrinfo *res = NULL;
    struct addrinfo *ai;
    char host[256];
    char port_str[16];
    size_t host_len;
    size_t port_len;
    size_t i;
    size_t colon = (size_t)-1;
    size_t want_workers;
    int want_queue;
    int fd = -1;
    int listen_family = AF_INET;
    int listen_port = 0;

    if (addr.ptr == NULL || addr.len == 0u || addr.len >= sizeof host + sizeof port_str) {
        return 0u;
    }
    for (i = addr.len; i > 0u; i--) {
        if (addr.ptr[i - 1u] == (uint8_t)':') {
            colon = i - 1u;
            break;
        }
    }
    if (colon == (size_t)-1) return 0u; /* require "host:port" (host may be empty) */
    host_len = colon;
    port_len = addr.len - colon - 1u;
    if (port_len == 0u || port_len >= sizeof port_str) return 0u;
    if (host_len >= 2u && addr.ptr[0] == (uint8_t)'[' && addr.ptr[host_len - 1u] == (uint8_t)']') {
        host_len -= 2u;
        if (host_len + 1u >= sizeof host) return 0u;
        memcpy(host, addr.ptr + 1, host_len);
    } else {
        if (host_len + 1u >= sizeof host) return 0u;
        memcpy(host, addr.ptr, host_len);
    }
    host[host_len] = '\0';
    memcpy(port_str, addr.ptr + colon + 1u, port_len);
    port_str[port_len] = '\0';
    {
        size_t port_num;
        if (!zrt_http_parse_dec((const uint8_t *)port_str, port_len, &port_num)) return 0u;
        if (port_num > 65535u) return 0u;
    }

    memset(&hints, 0, sizeof hints);
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_flags = AI_PASSIVE;
    if (getaddrinfo(host_len == 0u ? NULL : host, port_str, &hints, &res) != 0) return 0u;
    for (ai = res; ai != NULL; ai = ai->ai_next) {
        int one = 1;
        int sock = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
        if (sock < 0) continue;
        (void)setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
        if (bind(sock, ai->ai_addr, ai->ai_addrlen) != 0) {
            close(sock);
            continue;
        }
        if (listen(sock, (int)ZRT_HTTP_BACKLOG) != 0) {
            close(sock);
            continue;
        }
        fd = sock;
        listen_family = ai->ai_family;
        break;
    }
    freeaddrinfo(res);
    if (fd < 0) return 0u;

    {
        struct sockaddr_storage ss;
        socklen_t slen = sizeof ss;
        memset(&ss, 0, sizeof ss);
        if (getsockname(fd, (struct sockaddr *)&ss, &slen) == 0) {
            char ip[64];
            ip[0] = '\0';
            if (ss.ss_family == AF_INET) {
                const struct sockaddr_in *sin = (const struct sockaddr_in *)(const void *)&ss;
                (void)inet_ntop(AF_INET, &sin->sin_addr, ip, sizeof ip);
                listen_port = (int)ntohs(sin->sin_port);
            } else if (ss.ss_family == AF_INET6) {
                const struct sockaddr_in6 *sin6 = (const struct sockaddr_in6 *)(const void *)&ss;
                (void)inet_ntop(AF_INET6, &sin6->sin6_addr, ip, sizeof ip);
                listen_port = (int)ntohs(sin6->sin6_port);
            }
            if (listen_family == AF_INET6) {
                (void)snprintf(host, sizeof host, "[%s]:%d", ip, listen_port);
            } else {
                (void)snprintf(host, sizeof host, "%s:%d", ip, listen_port);
            }
        }
    }

    want_workers = workers == 0u ? ZRT_HTTP_WORKERS_DEFAULT : workers;
    if (want_workers > ZRT_HTTP_WORKERS_MAX) want_workers = ZRT_HTTP_WORKERS_MAX;
    {
        /* M3-3: env > argument > default for the worker count. */
        int env_workers = zrt_http_env_int("ZRT_HTTP_WORKERS", 0, 0, (int)ZRT_HTTP_WORKERS_MAX);
        if (env_workers > 0) want_workers = (size_t)env_workers;
    }
    want_queue = queue_cap == 0u ? (int)ZRT_HTTP_QUEUE_DEFAULT : (int)queue_cap;
    if (want_queue < 1) want_queue = 1;
    if ((size_t)want_queue > ZRT_HTTP_QUEUE_MAX) want_queue = (int)ZRT_HTTP_QUEUE_MAX;

    srv = (struct zrt_http_server *)calloc(1u, sizeof *srv);
    if (srv == NULL) {
        close(fd);
        return 0u;
    }
    if (pthread_mutex_init(&srv->mu, NULL) != 0) {
        free(srv);
        close(fd);
        return 0u;
    }
    if (pthread_cond_init(&srv->cond, NULL) != 0) {
        (void)pthread_mutex_destroy(&srv->mu);
        free(srv);
        close(fd);
        return 0u;
    }
    srv->queue = (int *)malloc((size_t)want_queue * sizeof(int));
    srv->threads = (pthread_t *)malloc(want_workers * sizeof(pthread_t));
    if (srv->queue == NULL || srv->threads == NULL) {
        free(srv->queue);
        free(srv->threads);
        (void)pthread_cond_destroy(&srv->cond);
        (void)pthread_mutex_destroy(&srv->mu);
        free(srv);
        close(fd);
        return 0u;
    }
    {
        size_t ri;
        for (ri = 0; ri < ZRT_HTTP_MAX_REACTORS; ri++) {
            srv->reactors[ri].srv = srv;
            srv->reactors[ri].index = ri;
            srv->reactors[ri].epoll_fd = -1;
            srv->reactors[ri].wake_fd = -1;
        }
    }
    if (pthread_mutex_init(&srv->ep_mu, NULL) != 0) {
        free(srv->queue);
        free(srv->threads);
        (void)pthread_cond_destroy(&srv->cond);
        (void)pthread_mutex_destroy(&srv->mu);
        free(srv);
        close(fd);
        return 0u;
    }
    srv->ep_mu_ok = 1;
    if (pthread_cond_init(&srv->ep_cond, NULL) != 0) {
        (void)pthread_mutex_destroy(&srv->ep_mu);
        srv->ep_mu_ok = 0;
        free(srv->queue);
        free(srv->threads);
        (void)pthread_cond_destroy(&srv->cond);
        (void)pthread_mutex_destroy(&srv->mu);
        free(srv);
        close(fd);
        return 0u;
    }
    srv->ep_cond_ok = 1;
    srv->listen_fd = fd;
    srv->bound_port = listen_port;
    srv->queue_cap = want_queue;
    srv->workers = want_workers;
    srv->max_conns = zrt_http_env_int("ZRT_HTTP_MAX_CONNS", ZRT_HTTP_MAX_CONNS_DEFAULT, 1,
                                      ZRT_HTTP_MAX_CONNS_MAX);
    srv->idle_ms = zrt_http_env_int("ZRT_HTTP_IDLE_MS", ZRT_HTTP_IDLE_MS_DEFAULT,
                                    ZRT_HTTP_ENV_IDLE_MIN_MS, ZRT_HTTP_ENV_IDLE_MAX_MS);
    srv->nreactors = (size_t)zrt_http_env_int("ZRT_HTTP_REACTORS", 1, 1,
                                              (int)ZRT_HTTP_MAX_REACTORS);
    srv->bound_len = strlen(host);
    if (srv->bound_len >= sizeof srv->bound_addr) srv->bound_len = sizeof srv->bound_addr - 1u;
    memcpy(srv->bound_addr, host, srv->bound_len);
    srv->bound_addr[srv->bound_len] = '\0';
    return (uint64_t)(uintptr_t)srv;
}

static struct zrt_http_server *zrt_http_server_ptr(uint64_t handle) {
    return (struct zrt_http_server *)(uintptr_t)handle;
}

/* M3-2: implemented in the epoll reactor section at the end of this file. */
static void zrt_http_epoll_server_cleanup(struct zrt_http_server *srv);
static void zrt_http_epoll_wake(struct zrt_http_server *srv, size_t reactor);
static int zrt_http_ep_detach_conn(struct zrt_http_request *req);
static int zrt_http_ep_set_blocking(int fd, int blocking);
static int zrt_http_server_run_legacy(uint64_t handle, zrt_http_handler handler, uint8_t *user);
#if !defined(ZRT_HTTP_LEGACY)
static int zrt_http_server_run_epoll(uint64_t handle, zrt_http_handler handler, uint8_t *user);
#endif

int zrt_http_server_bound_port(uint64_t handle) {
    struct zrt_http_server *srv = zrt_http_server_ptr(handle);
    if (srv == NULL) return -1;
    return srv->bound_port;
}

zstr zrt_http_server_bound_addr(uint64_t handle) {
    struct zrt_http_server *srv = zrt_http_server_ptr(handle);
    zstr out;
    if (srv == NULL) {
        out.ptr = NULL;
        out.len = 0;
        return out;
    }
    return zstr_make((const uint8_t *)srv->bound_addr, srv->bound_len);
}

uint64_t zrt_http_server_requests(uint64_t handle) {
    struct zrt_http_server *srv = zrt_http_server_ptr(handle);
    if (srv == NULL) return 0u;
    return __atomic_load_n(&srv->requests, __ATOMIC_SEQ_CST);
}

uint64_t zrt_http_server_errors(uint64_t handle) {
    struct zrt_http_server *srv = zrt_http_server_ptr(handle);
    if (srv == NULL) return 0u;
    return __atomic_load_n(&srv->errors, __ATOMIC_SEQ_CST);
}

/* M3-5 stats extension (all monotonic except live_conns). */
uint64_t zrt_http_server_accepted(uint64_t handle) {
    struct zrt_http_server *srv = zrt_http_server_ptr(handle);
    if (srv == NULL) return 0u;
    return __atomic_load_n(&srv->accepted, __ATOMIC_RELAXED);
}

uint64_t zrt_http_server_closed(uint64_t handle) {
    struct zrt_http_server *srv = zrt_http_server_ptr(handle);
    if (srv == NULL) return 0u;
    return __atomic_load_n(&srv->closed, __ATOMIC_RELAXED);
}

uint64_t zrt_http_server_live_conns(uint64_t handle) {
    struct zrt_http_server *srv = zrt_http_server_ptr(handle);
    if (srv == NULL) return 0u;
    return __atomic_load_n(&srv->live_conns, __ATOMIC_RELAXED);
}

uint64_t zrt_http_server_reactor_count(uint64_t handle) {
    struct zrt_http_server *srv = zrt_http_server_ptr(handle);
    if (srv == NULL) return 0u;
    return (uint64_t)srv->nreactors;
}

uint64_t zrt_http_server_queue_rejects(uint64_t handle) {
    struct zrt_http_server *srv = zrt_http_server_ptr(handle);
    if (srv == NULL) return 0u;
    return __atomic_load_n(&srv->queue_rejects, __ATOMIC_RELAXED);
}

int zrt_http_server_stop(uint64_t handle) {
    struct zrt_http_server *srv = zrt_http_server_ptr(handle);
    if (srv == NULL) return (int)ZRT_ERR_HTTP_INVALID;
    __atomic_store_n(&srv->stop, 1, __ATOMIC_SEQ_CST);
    if (srv->ep_mu_ok) {
        pthread_mutex_lock(&srv->ep_mu);
        if (srv->ep_cond_ok) (void)pthread_cond_broadcast(&srv->ep_cond);
        pthread_mutex_unlock(&srv->ep_mu);
    }
    {
        size_t r;
        for (r = 0; r < srv->nreactors && r < ZRT_HTTP_MAX_REACTORS; r++) {
            zrt_http_epoll_wake(srv, r);
        }
    }
    pthread_mutex_lock(&srv->mu);
    (void)pthread_cond_broadcast(&srv->cond);
    pthread_mutex_unlock(&srv->mu);
    return 0;
}

void zrt_http_server_free(uint64_t handle) {
    struct zrt_http_server *srv = zrt_http_server_ptr(handle);
    if (srv == NULL) return;
    if (srv->listen_fd >= 0) {
        close(srv->listen_fd);
        srv->listen_fd = -1;
    }
    zrt_http_epoll_server_cleanup(srv);
    if (srv->ep_cond_ok) (void)pthread_cond_destroy(&srv->ep_cond);
    if (srv->ep_mu_ok) (void)pthread_mutex_destroy(&srv->ep_mu);
    (void)pthread_cond_destroy(&srv->cond);
    (void)pthread_mutex_destroy(&srv->mu);
    free(srv->queue);
    free(srv->threads);
    free(srv);
}

/* ------------------------------------------------------------------------- */
/* Connection I/O + request parsing                                          */
/* ------------------------------------------------------------------------- */

static int zrt_http_fill(zrt_http_conn *cn) {
    for (;;) {
        ssize_t n = recv(cn->fd, cn->rbuf, cn->rcap, 0);
        if (n > 0) {
            cn->rpos = 0;
            cn->rlen = (size_t)n;
            return 1;
        }
        if (n == 0) return 0;
        if (errno == EINTR) continue;
        return -1; /* EAGAIN/EWOULDBLOCK (SO_RCVTIMEO) or hard error */
    }
}

/* 1 = line, 0 = EOF, -1 = timeout/error, -2 = line too long. *out_len receives
 * the number of bytes copied in every case (partial length on failure). */
static int zrt_http_read_line(zrt_http_conn *cn, uint8_t *out, size_t cap, size_t *out_len) {
    size_t used = 0;
    for (;;) {
        while (cn->rpos < cn->rlen) {
            uint8_t ch = cn->rbuf[cn->rpos];
            cn->rpos += 1u;
            if (ch == (uint8_t)'\n') {
                if (used > 0u && out[used - 1u] == (uint8_t)'\r') used -= 1u;
                *out_len = used;
                return 1;
            }
            if (used >= cap) {
                *out_len = used;
                return -2;
            }
            out[used] = ch;
            used += 1u;
        }
        {
            int r = zrt_http_fill(cn);
            if (r <= 0) {
                *out_len = used;
                return r;
            }
        }
    }
}

/* 1 = ok, 0 = EOF, -1 = timeout/error. */
static int zrt_http_read_exact(zrt_http_conn *cn, uint8_t *dst, size_t n) {
    size_t got = 0;
    while (got < n) {
        if (cn->rpos < cn->rlen) {
            size_t avail = cn->rlen - cn->rpos;
            size_t take = (avail < n - got) ? avail : (n - got);
            memcpy(dst + got, cn->rbuf + cn->rpos, take);
            cn->rpos += take;
            got += take;
        } else {
            int r = zrt_http_fill(cn);
            if (r <= 0) return r;
        }
    }
    return 1;
}

static int zrt_http_conn_ensure_body(zrt_http_conn *cn, size_t need) {
    uint8_t *grown;
    if (need <= cn->body_cap) return 1;
    grown = (uint8_t *)realloc(cn->body_buf, need);
    if (grown == NULL) return 0;
    cn->body_buf = grown;
    cn->body_cap = need;
    return 1;
}

enum {
    ZRT_HTTP_REQ_OK = 0,
    ZRT_HTTP_REQ_BAD = 1,
    ZRT_HTTP_REQ_HEADERS_TOO_LARGE = 2,
    ZRT_HTTP_REQ_BODY_TOO_LARGE = 3,
    ZRT_HTTP_REQ_TIMEOUT = 4,
    ZRT_HTTP_REQ_CLOSED = 5
};

static const zrt_http_header *zrt_http_req_find_header(const zrt_http_request *req, const char *name) {
    size_t i;
    for (i = 0; i < req->header_count; i++) {
        if (zrt_http_ieq(req->headers[i].name, req->headers[i].name_len, name)) {
            return &req->headers[i];
        }
    }
    return NULL;
}

/* Parse one request from the buffered connection into *req. */
static int zrt_http_read_request(zrt_http_conn *cn, zrt_http_request *req) {
    size_t line_len = 0;
    size_t i;
    int r;
    int skips = 0;

    memset(req, 0, sizeof *req);
    for (;;) {
        r = zrt_http_read_line(cn, cn->start_line, ZRT_HTTP_MAX_LINE, &line_len);
        if (r == -2) return ZRT_HTTP_REQ_HEADERS_TOO_LARGE;
        if (r == 0) return ZRT_HTTP_REQ_CLOSED;
        if (r == -1) return line_len > 0u ? ZRT_HTTP_REQ_TIMEOUT : ZRT_HTTP_REQ_CLOSED;
        if (line_len == 0u) {
            skips += 1;
            if (skips > 2) return ZRT_HTTP_REQ_BAD;
            continue;
        }
        break;
    }

    /* Request line: METHOD SP TARGET SP HTTP/1.x */
    {
        size_t sp1 = 0;
        size_t sp2 = 0;
        while (sp1 < line_len && cn->start_line[sp1] != (uint8_t)' ') sp1 += 1u;
        if (sp1 == 0u || sp1 >= line_len) return ZRT_HTTP_REQ_BAD;
        sp2 = sp1 + 1u;
        while (sp2 < line_len && cn->start_line[sp2] != (uint8_t)' ') sp2 += 1u;
        if (sp2 >= line_len) return ZRT_HTTP_REQ_BAD;
        req->method = cn->start_line;
        req->method_len = sp1;
        req->path = cn->start_line + sp1 + 1u;
        req->path_len = sp2 - sp1 - 1u;
        if (req->path_len == 0u || req->path[0] != (uint8_t)'/') return ZRT_HTTP_REQ_BAD;
        {
            const uint8_t *ver = cn->start_line + sp2 + 1u;
            size_t vn = line_len - sp2 - 1u;
            if (vn != 8u || memcmp(ver, "HTTP/1.", 7) != 0) return ZRT_HTTP_REQ_BAD;
            if (ver[7] == (uint8_t)'1') {
                req->version = 11;
            } else if (ver[7] == (uint8_t)'0') {
                req->version = 10;
            } else {
                return ZRT_HTTP_REQ_BAD;
            }
        }
        /* split path / query */
        for (i = 0; i < req->path_len; i++) {
            if (req->path[i] == (uint8_t)'?') {
                req->query = req->path + i + 1u;
                req->query_len = req->path_len - i - 1u;
                req->path_len = i;
                break;
            }
        }
        for (i = 0; i < req->method_len; i++) {
            if (!zrt_http_is_token_char(req->method[i])) return ZRT_HTTP_REQ_BAD;
        }
        if (req->method_len == 4u && memcmp(req->method, "HEAD", 4) == 0) req->is_head = 1;
    }

    /* Headers */
    {
        size_t total = 0;
        cn->hdr_used = 0;
        for (;;) {
            r = zrt_http_read_line(cn, cn->line, ZRT_HTTP_MAX_LINE, &line_len);
            if (r == -2) return ZRT_HTTP_REQ_HEADERS_TOO_LARGE;
            if (r == 0) return ZRT_HTTP_REQ_BAD;
            if (r == -1) return line_len > 0u ? ZRT_HTTP_REQ_TIMEOUT : ZRT_HTTP_REQ_BAD;
            if (line_len == 0u) break;
            total += line_len + 2u;
            if (total > ZRT_HTTP_MAX_HEADERS_TOTAL) return ZRT_HTTP_REQ_HEADERS_TOO_LARGE;
            if (req->header_count >= ZRT_HTTP_MAX_HEADERS) return ZRT_HTTP_REQ_HEADERS_TOO_LARGE;
            if (cn->hdr_used + line_len + 1u > cn->hdr_cap) return ZRT_HTTP_REQ_HEADERS_TOO_LARGE;
            {
                uint8_t *base = cn->hdr_buf + cn->hdr_used;
                size_t colon = 0;
                size_t vstart;
                size_t vend;
                memcpy(base, cn->line, line_len);
                base[line_len] = 0;
                while (colon < line_len && base[colon] != (uint8_t)':') colon += 1u;
                if (colon == 0u || colon >= line_len) return ZRT_HTTP_REQ_BAD;
                for (i = 0; i < colon; i++) {
                    if (!zrt_http_is_token_char(base[i])) return ZRT_HTTP_REQ_BAD;
                }
                vstart = colon + 1u;
                while (vstart < line_len && (base[vstart] == (uint8_t)' ' || base[vstart] == (uint8_t)'\t')) {
                    vstart += 1u;
                }
                vend = line_len;
                while (vend > vstart && (base[vend - 1u] == (uint8_t)' ' || base[vend - 1u] == (uint8_t)'\t')) {
                    vend -= 1u;
                }
                req->headers[req->header_count].name = base;
                req->headers[req->header_count].name_len = colon;
                req->headers[req->header_count].value = base + vstart;
                req->headers[req->header_count].value_len = vend - vstart;
                req->header_count += 1u;
                cn->hdr_used += line_len + 1u;
            }
        }
    }

    /* Basic HTTP/1.1 Host validation: exactly one Host header (§15.2). */
    if (req->version == 11) {
        size_t host_count = 0;
        for (i = 0; i < req->header_count; i++) {
            if (zrt_http_ieq(req->headers[i].name, req->headers[i].name_len, "host")) {
                host_count += 1u;
            }
        }
        if (host_count != 1u) return ZRT_HTTP_REQ_BAD;
    }

    /* Body: Transfer-Encoding: chunked wins over Content-Length. */
    {
        const zrt_http_header *te = zrt_http_req_find_header(req, "transfer-encoding");
        const zrt_http_header *cl = zrt_http_req_find_header(req, "content-length");
        int chunked = te != NULL && zrt_http_icontains(te->value, te->value_len, "chunked");
        if (chunked) {
            size_t body_len = 0;
            for (;;) {
                size_t hex_len;
                size_t chunk = 0;
                size_t semi;
                r = zrt_http_read_line(cn, cn->line, ZRT_HTTP_MAX_LINE, &line_len);
                if (r == -2) return ZRT_HTTP_REQ_BAD;
                if (r == 0) return ZRT_HTTP_REQ_BAD;
                if (r == -1) return ZRT_HTTP_REQ_TIMEOUT;
                hex_len = line_len;
                for (semi = 0; semi < line_len; semi++) {
                    if (cn->line[semi] == (uint8_t)';') {
                        hex_len = semi;
                        break;
                    }
                }
                while (hex_len > 0u && (cn->line[hex_len - 1u] == (uint8_t)' ' || cn->line[hex_len - 1u] == (uint8_t)'\t')) {
                    hex_len -= 1u;
                }
                {
                    size_t hs = 0;
                    while (hs < hex_len && (cn->line[hs] == (uint8_t)' ' || cn->line[hs] == (uint8_t)'\t')) hs += 1u;
                    if (!zrt_http_parse_hex(cn->line + hs, hex_len - hs, &chunk)) return ZRT_HTTP_REQ_BAD;
                }
                if (chunk == 0u) {
                    /* trailers: consume and count against the header budget */
                    size_t total = 0;
                    for (;;) {
                        r = zrt_http_read_line(cn, cn->line, ZRT_HTTP_MAX_LINE, &line_len);
                        if (r == -2) return ZRT_HTTP_REQ_HEADERS_TOO_LARGE;
                        if (r == 0) return ZRT_HTTP_REQ_BAD;
                        if (r == -1) return ZRT_HTTP_REQ_TIMEOUT;
                        if (line_len == 0u) break;
                        total += line_len + 2u;
                        if (total > ZRT_HTTP_MAX_HEADERS_TOTAL) return ZRT_HTTP_REQ_HEADERS_TOO_LARGE;
                    }
                    break;
                }
                if (chunk > ZRT_HTTP_MAX_BODY || body_len > ZRT_HTTP_MAX_BODY - chunk) {
                    return ZRT_HTTP_REQ_BODY_TOO_LARGE;
                }
                if (!zrt_http_conn_ensure_body(cn, body_len + chunk)) return ZRT_HTTP_REQ_BAD;
                {
                    int rr = zrt_http_read_exact(cn, cn->body_buf + body_len, chunk);
                    if (rr == 0) return ZRT_HTTP_REQ_BAD; /* truncated body */
                    if (rr != 1) return ZRT_HTTP_REQ_TIMEOUT;
                }
                body_len += chunk;
                {
                    uint8_t crlf[2];
                    int rr = zrt_http_read_exact(cn, crlf, 2u);
                    if (rr == 0) return ZRT_HTTP_REQ_BAD;
                    if (rr != 1) return ZRT_HTTP_REQ_TIMEOUT;
                    if (crlf[0] != (uint8_t)'\r' || crlf[1] != (uint8_t)'\n') return ZRT_HTTP_REQ_BAD;
                }
            }
            req->body = cn->body_buf;
            req->body_len = body_len;
        } else if (cl != NULL) {
            size_t want = 0;
            size_t k;
            if (!zrt_http_parse_dec(cl->value, cl->value_len, &want)) return ZRT_HTTP_REQ_BAD;
            {
                /* duplicate Content-Length headers must agree */
                for (k = 0; k < req->header_count; k++) {
                    if (&req->headers[k] == cl) continue;
                    if (zrt_http_ieq(req->headers[k].name, req->headers[k].name_len, "content-length")) {
                        size_t other = 0;
                        if (!zrt_http_parse_dec(req->headers[k].value, req->headers[k].value_len, &other)) {
                            return ZRT_HTTP_REQ_BAD;
                        }
                        if (other != want) return ZRT_HTTP_REQ_BAD;
                    }
                }
            }
            if (want > ZRT_HTTP_MAX_BODY) return ZRT_HTTP_REQ_BODY_TOO_LARGE;
            if (want > 0u) {
                int rr;
                if (!zrt_http_conn_ensure_body(cn, want)) return ZRT_HTTP_REQ_BAD;
                rr = zrt_http_read_exact(cn, cn->body_buf, want);
                if (rr == 0) return ZRT_HTTP_REQ_BAD; /* truncated body */
                if (rr != 1) return ZRT_HTTP_REQ_TIMEOUT;
                req->body = cn->body_buf;
                req->body_len = want;
            }
        }
    }

    /* keep-alive */
    {
        const zrt_http_header *conn = zrt_http_req_find_header(req, "connection");
        int keep = req->version == 11 ? 1 : 0;
        if (conn != NULL) {
            if (zrt_http_icontains(conn->value, conn->value_len, "close")) {
                keep = 0;
            } else if (req->version == 10 && zrt_http_icontains(conn->value, conn->value_len, "keep-alive")) {
                keep = 1;
            }
        }
        req->keep_alive = keep;
    }
    return ZRT_HTTP_REQ_OK;
}

/* ------------------------------------------------------------------------- */
/* Response writing                                                          */
/* ------------------------------------------------------------------------- */

/* Builds the status line + Date/Server + runtime-managed headers into `hdr`.
 * Returns 1 on success; on success the out-parameters describe the framing
 * decisions (keep-alive, chunked, no-body). Shared by the blocking writer and
 * the epoll renderer. */
static int zrt_http_build_response_headers(const zrt_http_request *req, zrt_http_response *res,
                                           char *hdr, size_t cap, size_t *hlen_out,
                                           int *keep_out, int *chunked_out, int *no_body_out) {
    char date[64];
    size_t hlen = 0;
    size_t i;
    int chunked = 0;
    int user_date = 0;
    int user_server = 0;
    int keep;
    int version;
    int no_body;

#define ZRT_HTTP_PUT(...)                                                           \
    do {                                                                            \
        int _n = snprintf(hdr + hlen, cap - hlen, __VA_ARGS__);                     \
        if (_n < 0 || (size_t)_n >= cap - hlen) return 0;                           \
        hlen += (size_t)_n;                                                         \
    } while (0)

    if (res->overflow) {
        res->status = 500;
        res->body_len = 0u;
    }
    version = req->version == 10 ? 10 : 11;
    keep = req->keep_alive;
    for (i = 0; i < res->header_count; i++) {
        const zrt_http_res_hdr *h = &res->headers[i];
        if (zrt_http_ieq(h->name, h->name_len, "date")) {
            user_date = 1;
        } else if (zrt_http_ieq(h->name, h->name_len, "server")) {
            user_server = 1;
        } else if (zrt_http_ieq(h->name, h->name_len, "connection")) {
            if (zrt_http_icontains(h->value, h->value_len, "close")) keep = 0;
        } else if (zrt_http_ieq(h->name, h->name_len, "transfer-encoding")) {
            if (zrt_http_icontains(h->value, h->value_len, "chunked")) chunked = 1;
        }
    }
    if (chunked && version == 10) {
        chunked = 0; /* HTTP/1.0: close-delimited body */
        keep = 0;
    }
    no_body = req->is_head || res->status == 204 || res->status == 304 ||
              (res->status >= 100 && res->status < 200);

    ZRT_HTTP_PUT("HTTP/1.%d %d %s\r\n", version == 11 ? 1 : 0, res->status,
                 zrt_http_reason(res->status));
    if (!user_date) {
        zrt_http_date(date, sizeof date);
        ZRT_HTTP_PUT("Date: %s\r\n", date);
    }
    if (!user_server) ZRT_HTTP_PUT("Server: z-http/1.0\r\n");
    if (chunked) {
        ZRT_HTTP_PUT("Transfer-Encoding: chunked\r\n");
    } else if (!(res->status == 204 || res->status == 304 ||
                 (res->status >= 100 && res->status < 200))) {
        ZRT_HTTP_PUT("Content-Length: %zu\r\n", res->body_len);
    }
    if (!keep) {
        ZRT_HTTP_PUT("Connection: close\r\n");
    } else if (version == 10) {
        ZRT_HTTP_PUT("Connection: keep-alive\r\n");
    }
    for (i = 0; i < res->header_count; i++) {
        const zrt_http_res_hdr *h = &res->headers[i];
        if (zrt_http_ieq(h->name, h->name_len, "content-length") ||
            zrt_http_ieq(h->name, h->name_len, "transfer-encoding") ||
            zrt_http_ieq(h->name, h->name_len, "connection")) {
            continue; /* runtime-managed */
        }
        ZRT_HTTP_PUT("%.*s: %.*s\r\n", (int)h->name_len, (const char *)h->name,
                     (int)h->value_len, (const char *)h->value);
    }
    ZRT_HTTP_PUT("\r\n");
#undef ZRT_HTTP_PUT

    *hlen_out = hlen;
    if (keep_out != NULL) *keep_out = keep;
    if (chunked_out != NULL) *chunked_out = chunked;
    if (no_body_out != NULL) *no_body_out = no_body;
    return 1;
}

static int zrt_http_write_response(zrt_http_conn *cn, const zrt_http_request *req,
                                   zrt_http_response *res, int *keep_out) {
    char hdr[4096];
    size_t hlen = 0u;
    int keep = 0;
    int chunked = 0;
    int no_body = 0;

    if (!zrt_http_build_response_headers(req, res, hdr, sizeof hdr, &hlen, &keep, &chunked,
                                         &no_body)) {
        return 0;
    }

    /* One scatter/gather send for the whole response: avoids Nagle stalls on
     * keep-alive connections (header + body otherwise go out as two writes). */
    {
        struct iovec iov[4];
        int iovcnt = 0;
        char chdr[32]; /* must outlive the iovec setup below (sendmsg uses it) */
        iov[iovcnt].iov_base = hdr;
        iov[iovcnt].iov_len = hlen;
        iovcnt += 1;
        if (!no_body) {
            if (chunked) {
                if (res->body_len > 0u) {
                    int n = snprintf(chdr, sizeof chdr, "%zx\r\n", res->body_len);
                    if (n <= 0) return 0;
                    iov[iovcnt].iov_base = chdr;
                    iov[iovcnt].iov_len = (size_t)n;
                    iovcnt += 1;
                    iov[iovcnt].iov_base = res->body;
                    iov[iovcnt].iov_len = res->body_len;
                    iovcnt += 1;
                    iov[iovcnt].iov_base = (void *)"\r\n0\r\n\r\n";
                    iov[iovcnt].iov_len = 7u;
                    iovcnt += 1;
                } else {
                    iov[iovcnt].iov_base = (void *)"0\r\n\r\n";
                    iov[iovcnt].iov_len = 5u;
                    iovcnt += 1;
                }
            } else if (res->body_len > 0u) {
                iov[iovcnt].iov_base = res->body;
                iov[iovcnt].iov_len = res->body_len;
                iovcnt += 1;
            }
        }
        if (!zrt_http_sendv_all(cn->fd, iov, iovcnt)) return 0;
    }
    if (keep_out != NULL) *keep_out = keep;
    return 1;
}

#if !defined(ZRT_HTTP_LEGACY)
/* M3-3: serialize a complete response (headers + body / chunked framing) into
 * a malloc'd buffer for the epoll EPOLLOUT pending queue. Returns 1 on success,
 * 0 when the response does not fit in `max_wire` bytes or allocation fails. */
static int zrt_http_render_response(const zrt_http_request *req, zrt_http_response *res,
                                    size_t max_wire, uint8_t **out, size_t *out_len,
                                    int *keep_out) {
    char hdr[4096];
    size_t hlen = 0u;
    int keep = 0;
    int chunked = 0;
    int no_body = 0;
    size_t wire;
    size_t off;
    uint8_t *buf;

    if (!zrt_http_build_response_headers(req, res, hdr, sizeof hdr, &hlen, &keep, &chunked,
                                         &no_body)) {
        return 0;
    }
    wire = hlen;
    if (!no_body) {
        if (chunked) {
            wire += res->body_len > 0u ? 32u + res->body_len + 7u : 5u;
        } else {
            wire += res->body_len;
        }
    }
    if (wire > max_wire) return 0;
    buf = (uint8_t *)malloc(wire == 0u ? 1u : wire);
    if (buf == NULL) return 0;
    memcpy(buf, hdr, hlen);
    off = hlen;
    if (!no_body) {
        if (chunked) {
            if (res->body_len > 0u) {
                int n = snprintf((char *)buf + off, wire - off, "%zx\r\n", res->body_len);
                if (n <= 0 || (size_t)n >= wire - off) {
                    free(buf);
                    return 0;
                }
                off += (size_t)n;
                memcpy(buf + off, res->body, res->body_len);
                off += res->body_len;
                memcpy(buf + off, "\r\n0\r\n\r\n", 7u);
                off += 7u;
            } else {
                memcpy(buf + off, "0\r\n\r\n", 5u);
                off += 5u;
            }
        } else if (res->body_len > 0u) {
            memcpy(buf + off, res->body, res->body_len);
            off += res->body_len;
        }
    }
    *out = buf;
    *out_len = off;
    if (keep_out != NULL) *keep_out = keep;
    return 1;
}
#endif /* !ZRT_HTTP_LEGACY */

static void zrt_http_send_error(int fd, int status) {
    char hdr[512];
    char date[64];
    int n;
    zrt_http_date(date, sizeof date);
    n = snprintf(hdr, sizeof hdr,
                 "HTTP/1.1 %d %s\r\nDate: %s\r\nServer: z-http/1.0\r\n"
                 "Content-Length: 0\r\nConnection: close\r\n\r\n",
                 status, zrt_http_reason(status), date);
    if (n > 0 && (size_t)n < sizeof hdr) {
        (void)zrt_http_send_all(fd, hdr, (size_t)n);
    }
}

/* Best-effort drain of unread request data so the response is not lost to a
 * TCP RST when the connection is closed right afterwards. */
static void zrt_http_drain(int fd) {
    uint8_t tmp[2048];
    size_t total = 0;
    for (;;) {
        ssize_t n = recv(fd, tmp, sizeof tmp, MSG_DONTWAIT);
        if (n > 0) {
            total += (size_t)n;
            if (total >= 262144u) break;
            continue;
        }
        if (n == 0) break;
        if (errno == EINTR) continue;
        break;
    }
}

/* ------------------------------------------------------------------------- */
/* Worker / connection loop                                                  */
/* ------------------------------------------------------------------------- */

/* Defined with the WebSocket section below (writes the 101 handshake). */
static int zrt_http_write_ws_101(int fd, struct zrt_http_request *req,
                                 struct zrt_http_response *res);

/* Returns 1 when the worker should close the connection fd, 0 when the fd
 * ownership was transferred to a WebSocket handler (zrt_http_req_take_conn). */
static int zrt_http_handle_connection(struct zrt_http_server *srv, int fd) {
    zrt_http_conn cn;
    unsigned served = 0;
    int close_fd = 1;

    memset(&cn, 0, sizeof cn);
    cn.fd = fd;
    cn.rcap = ZRT_HTTP_READ_BUF;
    cn.hdr_cap = ZRT_HTTP_HDR_BUF;
    cn.rbuf = (uint8_t *)malloc(cn.rcap);
    cn.hdr_buf = (uint8_t *)malloc(cn.hdr_cap);
    if (cn.rbuf == NULL || cn.hdr_buf == NULL) {
        free(cn.rbuf);
        free(cn.hdr_buf);
        zrt_http_send_error(fd, 500);
        return 1;
    }
    while (served < ZRT_HTTP_MAX_KEEPALIVE_REQUESTS) {
        zrt_http_request req;
        zrt_http_response res;
        int rc;
        int keep = 0;
        int status = 0;

        if (zrt_http_stop_requested(srv)) break;
        rc = zrt_http_read_request(&cn, &req);
        if (rc != ZRT_HTTP_REQ_OK) {
            if (rc == ZRT_HTTP_REQ_HEADERS_TOO_LARGE) status = 431;
            else if (rc == ZRT_HTTP_REQ_BODY_TOO_LARGE) status = 413;
            else if (rc == ZRT_HTTP_REQ_TIMEOUT) status = 408;
            else if (rc == ZRT_HTTP_REQ_BAD) status = 400;
            if (status != 0) {
                __atomic_fetch_add(&srv->errors, 1u, __ATOMIC_SEQ_CST);
                zrt_http_send_error(fd, status);
                zrt_http_drain(fd);
            }
            break;
        }
        served += 1u;
        __atomic_fetch_add(&srv->requests, 1u, __ATOMIC_SEQ_CST);
        memset(&res, 0, sizeof res);
        res.status = 200;
        res.request = &req;
        req.response = &res;
        req.fd = (int64_t)fd;
        req.conn_taken = 0;
        if (srv->handler != NULL) {
            uint64_t req_h = (uint64_t)(uintptr_t)&req;
            uint64_t res_h = (uint64_t)(uintptr_t)&res;
            int hr = srv->handler(req_h, res_h, srv->user);
            if (hr != 0) {
                __atomic_fetch_add(&srv->errors, 1u, __ATOMIC_SEQ_CST);
                res.status = 500;
                res.header_count = 0;
                res.hdr_used = 0;
                res.body_len = 0;
            }
        }
        if (req.conn_taken) {
            /* WebSocket upgrade: take_conn already wrote 101; the handler owns
             * (and must close) the fd. No normal response, no keep-alive. */
            free(res.body);
            close_fd = 0;
            break;
        }
        if (res.upgrade_ws) {
            /* Handler asked for an upgrade but never took the connection:
             * finish the 101 (best effort), then close (no WS loop can run). */
            __atomic_fetch_add(&srv->errors, 1u, __ATOMIC_SEQ_CST);
            (void)zrt_http_write_ws_101(fd, &req, &res);
            free(res.body);
            break;
        }
        if (!zrt_http_write_response(&cn, &req, &res, &keep)) {
            __atomic_fetch_add(&srv->errors, 1u, __ATOMIC_SEQ_CST);
            free(res.body);
            break;
        }
        free(res.body);
        if (!keep || zrt_http_stop_requested(srv)) break;
    }
    free(cn.rbuf);
    free(cn.hdr_buf);
    free(cn.body_buf);
    return close_fd;
}

static void *zrt_http_worker_main(void *arg) {
    struct zrt_http_server *srv = (struct zrt_http_server *)arg;
    for (;;) {
        int fd = -1;
        pthread_mutex_lock(&srv->mu);
        while (srv->queue_len == 0 && !zrt_http_stop_requested(srv)) {
            struct timespec ts;
            if (clock_gettime(CLOCK_REALTIME, &ts) != 0) {
                ts.tv_sec = 0;
                ts.tv_nsec = 0;
            }
            ts.tv_nsec += (long)ZRT_HTTP_ACCEPT_POLL_MS * 1000000L;
            if (ts.tv_nsec >= 1000000000L) {
                ts.tv_sec += 1;
                ts.tv_nsec -= 1000000000L;
            }
            (void)pthread_cond_timedwait(&srv->cond, &srv->mu, &ts);
        }
        if (srv->queue_len > 0) {
            fd = srv->queue[srv->queue_head];
            srv->queue_head = (srv->queue_head + 1) % srv->queue_cap;
            srv->queue_len -= 1;
        }
        pthread_mutex_unlock(&srv->mu);
        if (fd < 0) return NULL; /* stop && queue drained */
        if (zrt_http_handle_connection(srv, fd)) close(fd);
    }
}

/* 1 = queued, 0 = server stopped, -1 = queue full. */
static int zrt_http_enqueue(struct zrt_http_server *srv, int fd) {
    int result = 0;
    pthread_mutex_lock(&srv->mu);
    if (zrt_http_stop_requested(srv)) {
        result = 0;
    } else if (srv->queue_len < srv->queue_cap) {
        int tail = (srv->queue_head + srv->queue_len) % srv->queue_cap;
        srv->queue[tail] = fd;
        srv->queue_len += 1;
        (void)pthread_cond_signal(&srv->cond);
        result = 1;
    } else {
        result = -1;
    }
    pthread_mutex_unlock(&srv->mu);
    return result;
}

static void zrt_http_reject_503(int fd) {
    zrt_http_send_error(fd, 503);
}

static int zrt_http_server_run_legacy(uint64_t handle, zrt_http_handler handler, uint8_t *user) {
    struct zrt_http_server *srv = zrt_http_server_ptr(handle);
    int cancel_code = 0;
    size_t i;

    if (srv == NULL) return (int)ZRT_ERR_HTTP_INVALID;
    (void)pthread_once(&zrt_http_signal_once, zrt_http_install_signals);

    pthread_mutex_lock(&srv->mu);
    if (srv->running) {
        pthread_mutex_unlock(&srv->mu);
        return (int)ZRT_ERR_HTTP_START;
    }
    if (zrt_http_stop_requested(srv)) {
        pthread_mutex_unlock(&srv->mu);
        return (int)ZRT_ERR_HTTP_STOPPED;
    }
    srv->running = 1;
    srv->handler = handler;
    srv->user = user;
    for (i = 0; i < srv->workers; i++) {
        if (pthread_create(&srv->threads[i], NULL, zrt_http_worker_main, srv) != 0) break;
        srv->nthreads += 1u;
    }
    if (srv->nthreads == 0u) {
        srv->running = 0;
        pthread_mutex_unlock(&srv->mu);
        return (int)ZRT_ERR_HTTP_START;
    }
    pthread_mutex_unlock(&srv->mu);

    while (!zrt_http_stop_requested(srv)) {
        struct pollfd pfd;
        int pr;
        cancel_code = zrt_check_cancelled();
        if (cancel_code != 0) break;
        pfd.fd = srv->listen_fd;
        pfd.events = POLLIN;
        pfd.revents = 0;
        pr = poll(&pfd, 1, ZRT_HTTP_ACCEPT_POLL_MS);
        if (pr < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (pr == 0) continue;
        {
            int fd = accept(srv->listen_fd, NULL, NULL);
            if (fd < 0) {
                if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) continue;
                break;
            }
            if (zrt_http_stop_requested(srv)) {
                close(fd);
                break;
            }
            zrt_http_set_socket_timeouts(fd);
            {
                int qr = zrt_http_enqueue(srv, fd);
                if (qr == 0) {
                    close(fd);
                } else if (qr < 0) {
                    __atomic_fetch_add(&srv->errors, 1u, __ATOMIC_SEQ_CST);
                    zrt_http_reject_503(fd);
                    zrt_http_drain(fd);
                    close(fd);
                }
            }
        }
    }

    __atomic_store_n(&srv->stop, 1, __ATOMIC_SEQ_CST);
    pthread_mutex_lock(&srv->mu);
    (void)pthread_cond_broadcast(&srv->cond);
    pthread_mutex_unlock(&srv->mu);
    for (i = 0; i < srv->nthreads; i++) {
        (void)pthread_join(srv->threads[i], NULL);
    }
    srv->nthreads = 0u;
    srv->running = 0;
    if (srv->listen_fd >= 0) {
        close(srv->listen_fd);
        srv->listen_fd = -1;
    }
    /* Scope cancellation maps to the reserved ZRT_ERR_CANCELLED code so the
     * std.http binding can recognise it without knowing the program's interned
     * `cancelled` code (std maps it to HttpError.stopped). */
    return cancel_code != 0 ? (int)ZRT_ERR_CANCELLED : 0;
}

/* ------------------------------------------------------------------------- */
/* Request accessors                                                         */
/* ------------------------------------------------------------------------- */

static zrt_http_request *zrt_http_req_ptr(uint64_t handle) {
    return (zrt_http_request *)(uintptr_t)handle;
}

static zrt_http_response *zrt_http_res_ptr(uint64_t handle) {
    return (zrt_http_response *)(uintptr_t)handle;
}

zstr zrt_http_req_method(uint64_t req) {
    zrt_http_request *r = zrt_http_req_ptr(req);
    zstr out;
    if (r == NULL) {
        out.ptr = NULL;
        out.len = 0;
        return out;
    }
    return zstr_make(r->method, r->method_len);
}

zstr zrt_http_req_path(uint64_t req) {
    zrt_http_request *r = zrt_http_req_ptr(req);
    zstr out;
    if (r == NULL) {
        out.ptr = NULL;
        out.len = 0;
        return out;
    }
    return zstr_make(r->path, r->path_len);
}

zstr zrt_http_req_query(uint64_t req) {
    zrt_http_request *r = zrt_http_req_ptr(req);
    zstr out;
    if (r == NULL) {
        out.ptr = NULL;
        out.len = 0;
        return out;
    }
    return zstr_make(r->query, r->query_len);
}

int zrt_http_req_version(uint64_t req) {
    zrt_http_request *r = zrt_http_req_ptr(req);
    if (r == NULL) return 0;
    return r->version;
}

int zrt_http_req_header(uint64_t req, zstr name, zstr *out) {
    zrt_http_request *r = zrt_http_req_ptr(req);
    size_t i;
    if (r == NULL || out == NULL) return -1;
    for (i = 0; i < r->header_count; i++) {
        if (zrt_http_ieq_bytes(r->headers[i].name, r->headers[i].name_len, name.ptr, name.len)) {
            out->ptr = r->headers[i].value;
            out->len = r->headers[i].value_len;
            return 0;
        }
    }
    out->ptr = NULL;
    out->len = 0;
    return 1;
}

zstr zrt_http_req_body(uint64_t req) {
    zrt_http_request *r = zrt_http_req_ptr(req);
    zstr out;
    if (r == NULL) {
        out.ptr = NULL;
        out.len = 0;
        return out;
    }
    return zstr_make(r->body, r->body_len);
}

uint8_t *zrt_http_req_body_ptr(uint64_t req, size_t *len) {
    zrt_http_request *r = zrt_http_req_ptr(req);
    if (r == NULL) {
        if (len != NULL) *len = 0u;
        return NULL;
    }
    if (len != NULL) *len = r->body_len;
    return (uint8_t *)(uintptr_t)r->body;
}

uint64_t zrt_http_req_ctx(uint64_t req) {
    zrt_http_request *r = zrt_http_req_ptr(req);
    if (r == NULL) return 0u;
    return r->ctx;
}

void zrt_http_req_set_ctx(uint64_t req, uint64_t ctx) {
    zrt_http_request *r = zrt_http_req_ptr(req);
    if (r == NULL) return;
    r->ctx = ctx;
}

/* ------------------------------------------------------------------------- */
/* Response setters                                                          */
/* ------------------------------------------------------------------------- */

int zrt_http_res_status(uint64_t res, int32_t code) {
    zrt_http_response *r = zrt_http_res_ptr(res);
    if (r == NULL) return -1;
    if (code < 100 || code > 999) return -1;
    r->status = (int)code;
    return 0;
}

static int zrt_http_res_header_ok(const uint8_t *p, size_t n) {
    size_t i;
    for (i = 0; i < n; i++) {
        if (p[i] == (uint8_t)'\r' || p[i] == (uint8_t)'\n' || p[i] == 0u) return 0;
    }
    return 1;
}

int zrt_http_res_header(uint64_t h, zstr key, zstr value) {
    zrt_http_response *r = zrt_http_res_ptr(h);
    uint8_t *name_copy;
    uint8_t *value_copy;
    if (r == NULL) return -1;
    if (key.ptr == NULL || key.len == 0u || value.ptr == NULL) return -1;
    if (r->header_count >= ZRT_HTTP_MAX_RES_HEADERS) {
        r->overflow = 1;
        return -1;
    }
    if (!zrt_http_res_header_ok(key.ptr, key.len) || !zrt_http_res_header_ok(value.ptr, value.len)) {
        return -1;
    }
    if (r->hdr_used + key.len + value.len + 2u > sizeof r->hdr_store) {
        r->overflow = 1;
        return -1;
    }
    name_copy = r->hdr_store + r->hdr_used;
    memcpy(name_copy, key.ptr, key.len);
    r->hdr_used += key.len;
    value_copy = r->hdr_store + r->hdr_used;
    memcpy(value_copy, value.ptr, value.len);
    r->hdr_used += value.len;
    r->headers[r->header_count].name = name_copy;
    r->headers[r->header_count].name_len = key.len;
    r->headers[r->header_count].value = value_copy;
    r->headers[r->header_count].value_len = value.len;
    r->header_count += 1u;
    return 0;
}

static int zrt_http_res_set_body(zrt_http_response *r, const uint8_t *data, size_t n) {
    uint8_t *grown;
    if (r == NULL) return -1;
    if (n > ZRT_HTTP_MAX_RES_BODY) {
        r->overflow = 1;
        return -1;
    }
    if (n == 0u) {
        r->body_len = 0u;
        return 0;
    }
    if (n > r->body_cap) {
        grown = (uint8_t *)realloc(r->body, n);
        if (grown == NULL) {
            r->overflow = 1;
            return -1;
        }
        r->body = grown;
        r->body_cap = n;
    }
    memcpy(r->body, data, n);
    r->body_len = n;
    return 0;
}

int zrt_http_res_body(uint64_t h, zstr body) {
    zrt_http_response *r = zrt_http_res_ptr(h);
    if (r == NULL) return -1;
    return zrt_http_res_set_body(r, body.ptr, body.len);
}

int zrt_http_res_body_ptr(uint64_t h, uint8_t *body, size_t len) {
    zrt_http_response *r = zrt_http_res_ptr(h);
    if (r == NULL) return -1;
    if (body == NULL && len != 0u) return -1;
    return zrt_http_res_set_body(r, body, len);
}

/* M3-3 minimal streaming API: bounded accumulation (<= 1 MiB), non-blocking;
 * overflow reports ZRT_ERR_HTTP_BACKPRESSURE. See zrt.h. */
int32_t zrt_http_res_stream_begin(uint64_t res_h, int32_t status, zstr content_type) {
    zrt_http_response *res = zrt_http_res_ptr(res_h);
    if (res == NULL) return (int32_t)ZRT_ERR_HTTP_INVALID;
    if (status < 100 || status > 999) return (int32_t)ZRT_ERR_HTTP_INVALID;
    res->status = (int)status;
    res->streaming = 1;
    res->body_len = 0u;
    if (content_type.ptr != NULL && content_type.len > 0u) {
        zstr key = zstr_make((const uint8_t *)"Content-Type", 12u);
        (void)zrt_http_res_header(res_h, key, content_type);
    }
    return 0;
}

int32_t zrt_http_res_stream_write(uint64_t res_h, zstr data) {
    zrt_http_response *res = zrt_http_res_ptr(res_h);
    uint8_t *grown;
    size_t need;
    if (res == NULL || !res->streaming) return (int32_t)ZRT_ERR_HTTP_INVALID;
    if (data.ptr == NULL && data.len != 0u) return (int32_t)ZRT_ERR_HTTP_INVALID;
    if (data.len == 0u) return 0;
    if (res->body_len > ZRT_HTTP_STREAM_MAX_BYTES ||
        data.len > ZRT_HTTP_STREAM_MAX_BYTES - res->body_len) {
        return (int32_t)ZRT_ERR_HTTP_BACKPRESSURE;
    }
    need = res->body_len + data.len;
    if (need > res->body_cap) {
        size_t ncap = res->body_cap == 0u ? 4096u : res->body_cap;
        while (ncap < need) ncap *= 2u;
        if (ncap > ZRT_HTTP_STREAM_MAX_BYTES) ncap = ZRT_HTTP_STREAM_MAX_BYTES;
        grown = (uint8_t *)realloc(res->body, ncap);
        if (grown == NULL) {
            res->overflow = 1;
            return (int32_t)ZRT_ERR_HTTP_BACKPRESSURE;
        }
        res->body = grown;
        res->body_cap = ncap;
    }
    memcpy(res->body + res->body_len, data.ptr, data.len);
    res->body_len = need;
    return 0;
}

int32_t zrt_http_res_stream_end(uint64_t res_h) {
    zrt_http_response *res = zrt_http_res_ptr(res_h);
    if (res == NULL || !res->streaming) return (int32_t)ZRT_ERR_HTTP_INVALID;
    res->streaming = 0;
    return 0;
}

/* ------------------------------------------------------------------------- */
/* Observability runtime helpers (RFC-0012, M2-11)                           */
/* ------------------------------------------------------------------------- */

static uint64_t zrt_timespec_ns(const struct timespec *ts) {
    return (uint64_t)ts->tv_sec * 1000000000ull + (uint64_t)ts->tv_nsec;
}

/* One-time (wall - monotonic) offset used only when CLOCK_REALTIME fails. */
static uint64_t zrt_wall_offset_ns;
static pthread_once_t zrt_wall_offset_once = PTHREAD_ONCE_INIT;

static void zrt_wall_offset_init(void) {
    struct timespec wall;
    struct timespec mono;
    if (clock_gettime(CLOCK_REALTIME, &wall) != 0) return;
    if (clock_gettime(CLOCK_MONOTONIC, &mono) != 0) return;
    zrt_wall_offset_ns = zrt_timespec_ns(&wall) - zrt_timespec_ns(&mono);
}

uint64_t zrt_wall_clock_ns(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_REALTIME, &ts) == 0) return zrt_timespec_ns(&ts);
    (void)pthread_once(&zrt_wall_offset_once, zrt_wall_offset_init);
    if (clock_gettime(CLOCK_MONOTONIC, &ts) == 0) return zrt_timespec_ns(&ts) + zrt_wall_offset_ns;
    return 0u;
}

/* --- Non-cryptographic PRNG (RFC-0012) ---------------------------------- */

static uint64_t zrt_random_seed;   /* __atomic: process seed, lazily set   */
static uint64_t zrt_random_calls;  /* __atomic: per-thread seed counter    */
static _Thread_local uint64_t zrt_random_tls_state;

static uint64_t zrt_splitmix64(uint64_t x) {
    x += 0x9E3779B97F4A7C15ull;
    x = (x ^ (x >> 30)) * 0xBF58476D1CE4E5B9ull;
    x = (x ^ (x >> 27)) * 0x94D049BB133111EBull;
    return x ^ (x >> 31);
}

static uint64_t zrt_random_process_seed(void) {
    uint64_t seed = __atomic_load_n(&zrt_random_seed, __ATOMIC_SEQ_CST);
    uint64_t candidate;
    uint64_t zero = 0u;
    if (seed != 0u) return seed;
    candidate = zrt_splitmix64(zrt_wall_clock_ns() ^
                               ((uint64_t)(uintptr_t)getpid() << 32) ^
                               (uint64_t)(uintptr_t)&zrt_random_seed);
    if (candidate == 0u) candidate = 0x9E3779B97F4A7C15ull;
    if (__atomic_compare_exchange_n(&zrt_random_seed, &zero, candidate, 0,
                                    __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST)) {
        return candidate;
    }
    return zero; /* lost the race: `zero` now holds the winner's seed */
}

uint64_t zrt_random_u64(void) {
    uint64_t state = zrt_random_tls_state;
    if (state == 0u) {
        uint64_t counter = __atomic_fetch_add(&zrt_random_calls, 1u, __ATOMIC_SEQ_CST);
        state = zrt_splitmix64(zrt_random_process_seed() ^
                               (counter * 0xD1B54A32D192ED03ull) ^
                               (uint64_t)(uintptr_t)&zrt_random_tls_state);
        if (state == 0u) state = 0x9E3779B97F4A7C15ull;
        zrt_random_tls_state = state;
    }
    /* xorshift64* (period 2^64-1, multiplier by Marsaglia). */
    state ^= state >> 12;
    state ^= state << 25;
    state ^= state >> 27;
    zrt_random_tls_state = state;
    return state * 2685821657736338717ull;
}


/* --- Process-wide static pointer slots (RFC-0012) ------------------------ */

static uint64_t zrt_static_slots[ZRT_STATIC_SLOT_COUNT];

uint64_t zrt_static_slot_get(int32_t slot) {
    if (slot < 0 || slot >= (int32_t)ZRT_STATIC_SLOT_COUNT) return 0u;
    return __atomic_load_n(&zrt_static_slots[(size_t)slot], __ATOMIC_SEQ_CST);
}

uint64_t zrt_static_slot_set(int32_t slot, uint64_t value) {
    if (slot < 0 || slot >= (int32_t)ZRT_STATIC_SLOT_COUNT) return 0u;
    return __atomic_exchange_n(&zrt_static_slots[(size_t)slot], value, __ATOMIC_SEQ_CST);
}


/* Non-inline `str` constructor for bindings (RFC-0012): see zrt.h. */
zstr zrt_str_make(uint8_t *ptr, size_t len) {
    return zstr_make(ptr, len);
}


/* ------------------------------------------------------------------------- */
/* Process args/env/exit + small file I/O (RFC-0014, M2-13)                  */
/* ------------------------------------------------------------------------- */

#define ZRT_FILE_PATH_MAX 4096u

static int zrt_os_argc;
static char **zrt_os_argv;

void zrt_set_args(int argc, char **argv) {
    zrt_os_argc = argc > 0 ? argc : 0;
    zrt_os_argv = argv;
}

size_t zrt_argc(void) {
    if (zrt_os_argc <= 0) return 0u;
    return (size_t)zrt_os_argc;
}

zstr zrt_arg(size_t i) {
    zstr out;
    out.ptr = NULL;
    out.len = 0u;
    if (zrt_os_argv == NULL || i >= zrt_argc()) return out;
    if (zrt_os_argv[i] == NULL) return out;
    out.ptr = (const uint8_t *)zrt_os_argv[i];
    out.len = strlen(zrt_os_argv[i]);
    return out;
}

zstr zrt_env(zstr name) {
    char key[256];
    const char *value;
    zstr out;
    size_t i;
    out.ptr = NULL;
    out.len = 0u;
    if (name.ptr == NULL || name.len == 0u || name.len >= sizeof key) return out;
    for (i = 0; i < name.len; i++) {
        if (name.ptr[i] == 0u) return out; /* embedded NUL: invalid name */
    }
    memcpy(key, name.ptr, name.len);
    key[name.len] = 0;
    value = getenv(key);
    if (value == NULL) return out;
    out.ptr = (const uint8_t *)value;
    out.len = strlen(value);
    return out;
}

void zrt_exit(int32_t code) {
    exit((int)code); /* flushes stdio; no Z cleanup (M2 has no global Drop) */
}

static int zrt_file_path(zstr path, char *out, size_t cap) {
    size_t i;
    if (path.ptr == NULL || path.len == 0u || path.len >= cap) return 0;
    for (i = 0; i < path.len; i++) {
        if (path.ptr[i] == 0u) return 0; /* embedded NUL has no filesystem meaning */
    }
    memcpy(out, path.ptr, path.len);
    out[path.len] = 0;
    return 1;
}

static int64_t zrt_file_errno(int err) {
    if (err == ENOENT || err == ENOTDIR) return (int64_t)ZRT_ERR_FILE_NOTFOUND;
    if (err == EACCES || err == EPERM) return (int64_t)ZRT_ERR_FILE_DENIED;
    return (int64_t)ZRT_ERR_FILE_IO;
}

int64_t zrt_file_read(zstr path, uint8_t *buf, size_t cap) {
    char cpath[ZRT_FILE_PATH_MAX];
    FILE *f;
    long size;
    size_t got = 0u;

    if (!zrt_file_path(path, cpath, sizeof cpath)) return (int64_t)ZRT_ERR_FILE_INVALID;
    if (buf == NULL && cap != 0u) return (int64_t)ZRT_ERR_FILE_INVALID;
    errno = 0;
    f = fopen(cpath, "rb");
    if (f == NULL) return zrt_file_errno(errno);
    if (fseek(f, 0, SEEK_END) != 0) {
        int err = errno;
        (void)fclose(f);
        return zrt_file_errno(err);
    }
    size = ftell(f);
    if (size < 0) {
        int err = errno;
        (void)fclose(f);
        return zrt_file_errno(err);
    }
    if ((int64_t)size > ZRT_FILE_MAX_BYTES || (uint64_t)size > (uint64_t)cap) {
        (void)fclose(f);
        return (int64_t)ZRT_ERR_FILE_TOOBIG;
    }
    if (fseek(f, 0, SEEK_SET) != 0) {
        int err = errno;
        (void)fclose(f);
        return zrt_file_errno(err);
    }
    if (size > 0) {
        got = fread(buf, 1u, (size_t)size, f);
        if (got != (size_t)size) {
            int err = ferror(f) ? errno : 0;
            (void)fclose(f);
            return zrt_file_errno(err != 0 ? err : EIO);
        }
    }
    if (fclose(f) != 0) return zrt_file_errno(errno);
    return (int64_t)size;
}

int64_t zrt_file_write(zstr path, uint8_t *buf, size_t len) {
    char cpath[ZRT_FILE_PATH_MAX];
    FILE *f;
    size_t put = 0u;

    if (!zrt_file_path(path, cpath, sizeof cpath)) return (int64_t)ZRT_ERR_FILE_INVALID;
    if (buf == NULL && len != 0u) return (int64_t)ZRT_ERR_FILE_INVALID;
    if (len > (size_t)ZRT_FILE_MAX_BYTES) return (int64_t)ZRT_ERR_FILE_TOOBIG;
    errno = 0;
    f = fopen(cpath, "wb");
    if (f == NULL) return zrt_file_errno(errno);
    if (len > 0u) {
        put = fwrite(buf, 1u, len, f);
        if (put != len) {
            int err = ferror(f) ? errno : 0;
            (void)fclose(f);
            return zrt_file_errno(err != 0 ? err : EIO);
        }
    }
    if (fclose(f) != 0) return zrt_file_errno(errno);
    return (int64_t)len;
}

int64_t zrt_file_size(zstr path) {
    char cpath[ZRT_FILE_PATH_MAX];
    struct stat st;
    if (!zrt_file_path(path, cpath, sizeof cpath)) return (int64_t)ZRT_ERR_FILE_INVALID;
    errno = 0;
    if (stat(cpath, &st) != 0) return zrt_file_errno(errno);
    if (!S_ISREG(st.st_mode)) return (int64_t)ZRT_ERR_FILE_IO;
    return (int64_t)st.st_size;
}

int32_t zrt_file_exists(zstr path) {
    char cpath[ZRT_FILE_PATH_MAX];
    struct stat st;
    if (!zrt_file_path(path, cpath, sizeof cpath)) return 0;
    return stat(cpath, &st) == 0 ? 1 : 0;
}


/* ------------------------------------------------------------------------- */
/* TCP client (M2-21)                                                        */
/* ------------------------------------------------------------------------- */

#define ZRT_NET_HOST_MAX 256u

static int zrt_net_fd_ok(int64_t fd) {
    return fd >= 0 && fd <= (int64_t)INT32_MAX;
}

static int zrt_net_configure(int fd, int timeout_ms) {
    struct timeval tv;
    int one = 1;
    int rc = 0;
    if (timeout_ms > 0) {
        tv.tv_sec = timeout_ms / 1000;
        tv.tv_usec = (long)(timeout_ms % 1000) * 1000L;
        if (setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv) != 0) rc = -1;
        if (setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv) != 0) rc = -1;
    }
    (void)setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
    return rc;
}

/* Non-blocking connect with a 5 s deadline, then back to blocking mode. */
static int zrt_net_connect_addr(int fd, const struct addrinfo *ai, int timeout_ms, int *err_out) {
    int flags;
    int rc;
    int err = 0;
    socklen_t elen = sizeof err;
    uint64_t deadline;

    *err_out = 0;
    flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0) {
        *err_out = errno;
        return 0;
    }
    if (fcntl(fd, F_SETFL, flags | O_NONBLOCK) != 0) {
        *err_out = errno;
        return 0;
    }
    rc = connect(fd, ai->ai_addr, ai->ai_addrlen);
    if (rc != 0) {
        if (errno != EINPROGRESS && errno != EINTR) {
            *err_out = errno;
            return 0;
        }
        deadline = zrt_now_ns() + (uint64_t)timeout_ms * 1000000ull;
        for (;;) {
            struct pollfd pfd;
            uint64_t now = zrt_now_ns();
            int remaining;
            int pr;
            if (now >= deadline) {
                *err_out = ETIMEDOUT;
                return 0;
            }
            remaining = (int)((deadline - now) / 1000000ull);
            if (remaining <= 0) remaining = 1;
            pfd.fd = fd;
            pfd.events = POLLOUT;
            pfd.revents = 0;
            pr = poll(&pfd, 1, remaining);
            if (pr < 0) {
                if (errno == EINTR) continue;
                *err_out = errno;
                return 0;
            }
            if (pr == 0) {
                *err_out = ETIMEDOUT;
                return 0;
            }
            break;
        }
        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &elen) != 0) {
            *err_out = errno;
            return 0;
        }
        if (err != 0) {
            *err_out = err;
            return 0;
        }
    }
    if (fcntl(fd, F_SETFL, flags) != 0) {
        *err_out = errno;
        return 0;
    }
    return 1;
}

int64_t zrt_net_connect(zstr host, uint16_t port) {
    char host_c[ZRT_NET_HOST_MAX];
    char service[16];
    struct addrinfo hints;
    struct addrinfo *res = NULL;
    struct addrinfo *ai;
    int64_t result = (int64_t)ZRT_ERR_NET_CONNECT;
    size_t i;

    if (host.ptr == NULL || host.len == 0u || host.len >= sizeof host_c) {
        return (int64_t)ZRT_ERR_NET_RESOLVE;
    }
    for (i = 0; i < host.len; i++) {
        if (host.ptr[i] == 0u) return (int64_t)ZRT_ERR_NET_RESOLVE;
    }
    memcpy(host_c, host.ptr, host.len);
    host_c[host.len] = 0;
    if (port == 0u) return (int64_t)ZRT_ERR_NET_INVALID;
    (void)snprintf(service, sizeof service, "%u", (unsigned)port);

    memset(&hints, 0, sizeof hints);
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_protocol = IPPROTO_TCP;
    if (getaddrinfo(host_c, service, &hints, &res) != 0) {
        return (int64_t)ZRT_ERR_NET_RESOLVE;
    }
    for (ai = res; ai != NULL; ai = ai->ai_next) {
        int fd = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
        int err = 0;
        if (fd < 0) {
            result = (int64_t)ZRT_ERR_NET_IO;
            continue;
        }
        if (zrt_net_connect_addr(fd, ai, ZRT_NET_CONNECT_MS, &err)) {
            (void)zrt_net_configure(fd, ZRT_NET_DEFAULT_MS);
            freeaddrinfo(res);
            return (int64_t)fd;
        }
        (void)close(fd);
        if (err == ECONNREFUSED || err == ETIMEDOUT || err == EHOSTUNREACH ||
            err == ENETUNREACH || err == ECONNRESET) {
            result = (int64_t)ZRT_ERR_NET_CONNECT;
        } else {
            result = (int64_t)ZRT_ERR_NET_IO;
        }
    }
    freeaddrinfo(res);
    return result;
}

int64_t zrt_net_send(int64_t fd, uint8_t *buf, size_t len) {
    size_t sent = 0;
    if (!zrt_net_fd_ok(fd) || (buf == NULL && len != 0u)) {
        return (int64_t)ZRT_ERR_NET_INVALID;
    }
    while (sent < len) {
        ssize_t n = send((int)fd, buf + sent, len - sent, MSG_NOSIGNAL);
        if (n < 0) {
            if (errno == EINTR) continue;
            return (int64_t)ZRT_ERR_NET_IO;
        }
        if (n == 0) return (int64_t)ZRT_ERR_NET_IO;
        sent += (size_t)n;
    }
    return (int64_t)sent;
}

int64_t zrt_net_recv(int64_t fd, uint8_t *buf, size_t cap) {
    if (!zrt_net_fd_ok(fd) || (buf == NULL && cap != 0u)) {
        return (int64_t)ZRT_ERR_NET_INVALID;
    }
    for (;;) {
        ssize_t n = recv((int)fd, buf, cap, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            return (int64_t)ZRT_ERR_NET_IO; /* includes SO_RCVTIMEO expiry */
        }
        return (int64_t)n; /* 0 = EOF */
    }
}

int32_t zrt_net_close(int64_t fd) {
    if (!zrt_net_fd_ok(fd)) return ZRT_ERR_NET_INVALID;
    if (close((int)fd) != 0) return ZRT_ERR_NET_IO;
    return 0;
}

int32_t zrt_net_set_timeout(int64_t fd, int32_t ms) {
    struct timeval tv;
    if (!zrt_net_fd_ok(fd) || ms < 0) return ZRT_ERR_NET_INVALID;
    tv.tv_sec = ms / 1000;
    tv.tv_usec = (long)(ms % 1000) * 1000L;
    if (setsockopt((int)fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv) != 0) {
        return ZRT_ERR_NET_IO;
    }
    if (setsockopt((int)fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv) != 0) {
        return ZRT_ERR_NET_IO;
    }
    return 0;
}


/* ------------------------------------------------------------------------- */
/* WebSocket server handshake + frames (RFC 6455, M2-24)                     */
/* ------------------------------------------------------------------------- */

/* --- self-contained SHA-1 (no deps) ------------------------------------- */

typedef struct zrt_sha1_ctx {
    uint32_t h[5];
    uint64_t total;
    uint8_t buf[64];
    size_t used;
} zrt_sha1_ctx;

static uint32_t zrt_sha1_rotl(uint32_t v, int bits) {
    return (v << bits) | (v >> (32 - bits));
}

static void zrt_sha1_init(zrt_sha1_ctx *c) {
    c->h[0] = 0x67452301u;
    c->h[1] = 0xEFCDAB89u;
    c->h[2] = 0x98BADCFEu;
    c->h[3] = 0x10325476u;
    c->h[4] = 0xC3D2E1F0u;
    c->total = 0u;
    c->used = 0u;
}

static void zrt_sha1_block(zrt_sha1_ctx *c, const uint8_t *p) {
    uint32_t w[80];
    uint32_t a;
    uint32_t b;
    uint32_t cc;
    uint32_t d;
    uint32_t e;
    uint32_t f;
    uint32_t k;
    uint32_t temp;
    int i;
    for (i = 0; i < 16; i++) {
        w[i] = ((uint32_t)p[4 * i] << 24) | ((uint32_t)p[4 * i + 1] << 16) |
               ((uint32_t)p[4 * i + 2] << 8) | (uint32_t)p[4 * i + 3];
    }
    for (i = 16; i < 80; i++) {
        w[i] = zrt_sha1_rotl(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);
    }
    a = c->h[0];
    b = c->h[1];
    cc = c->h[2];
    d = c->h[3];
    e = c->h[4];
    for (i = 0; i < 80; i++) {
        if (i < 20) {
            f = (b & cc) | ((~b) & d);
            k = 0x5A827999u;
        } else if (i < 40) {
            f = b ^ cc ^ d;
            k = 0x6ED9EBA1u;
        } else if (i < 60) {
            f = (b & cc) | (b & d) | (cc & d);
            k = 0x8F1BBCDCu;
        } else {
            f = b ^ cc ^ d;
            k = 0xCA62C1D6u;
        }
        temp = zrt_sha1_rotl(a, 5) + f + e + k + w[i];
        e = d;
        d = cc;
        cc = zrt_sha1_rotl(b, 30);
        b = a;
        a = temp;
    }
    c->h[0] += a;
    c->h[1] += b;
    c->h[2] += cc;
    c->h[3] += d;
    c->h[4] += e;
}

static void zrt_sha1_update(zrt_sha1_ctx *c, const uint8_t *data, size_t len) {
    c->total += (uint64_t)len;
    while (len > 0u) {
        size_t take;
        if (c->used == 0u && len >= 64u) {
            zrt_sha1_block(c, data);
            data += 64u;
            len -= 64u;
            continue;
        }
        take = 64u - c->used;
        if (take > len) take = len;
        memcpy(c->buf + c->used, data, take);
        c->used += take;
        data += take;
        len -= take;
        if (c->used == 64u) {
            zrt_sha1_block(c, c->buf);
            c->used = 0u;
        }
    }
}

static void zrt_sha1_final(zrt_sha1_ctx *c, uint8_t out[20]) {
    uint64_t bits = c->total * 8u;
    uint8_t pad[64];
    uint8_t lenbuf[8];
    size_t padlen;
    int i;
    memset(pad, 0, sizeof pad);
    pad[0] = 0x80u;
    padlen = c->used < 56u ? 56u - c->used : 120u - c->used;
    zrt_sha1_update(c, pad, padlen);
    for (i = 0; i < 8; i++) lenbuf[i] = (uint8_t)(bits >> (56 - 8 * i));
    zrt_sha1_update(c, lenbuf, 8u);
    for (i = 0; i < 5; i++) {
        out[4 * i] = (uint8_t)(c->h[i] >> 24);
        out[4 * i + 1] = (uint8_t)(c->h[i] >> 16);
        out[4 * i + 2] = (uint8_t)(c->h[i] >> 8);
        out[4 * i + 3] = (uint8_t)c->h[i];
    }
}

/* --- base64 (standard alphabet + '=' padding) --------------------------- */

static void zrt_base64_encode(const uint8_t *in, size_t n, char *out) {
    static const char tbl[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    size_t i = 0u;
    size_t o = 0u;
    while (i + 3u <= n) {
        out[o++] = tbl[in[i] >> 2];
        out[o++] = tbl[((in[i] & 0x03u) << 4) | (in[i + 1u] >> 4)];
        out[o++] = tbl[((in[i + 1u] & 0x0Fu) << 2) | (in[i + 2u] >> 6)];
        out[o++] = tbl[in[i + 2u] & 0x3Fu];
        i += 3u;
    }
    if (n - i == 1u) {
        out[o++] = tbl[in[i] >> 2];
        out[o++] = tbl[(in[i] & 0x03u) << 4];
        out[o++] = '=';
        out[o++] = '=';
    } else if (n - i == 2u) {
        out[o++] = tbl[in[i] >> 2];
        out[o++] = tbl[((in[i] & 0x03u) << 4) | (in[i + 1u] >> 4)];
        out[o++] = tbl[(in[i + 1u] & 0x0Fu) << 2];
        out[o++] = '=';
    }
    out[o] = 0;
}

static int zrt_ws_compute_accept(const uint8_t *key, size_t key_len, char *out) {
    static const char guid[] = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
    zrt_sha1_ctx ctx;
    uint8_t digest[20];
    if (key == NULL || out == NULL) return 0;
    zrt_sha1_init(&ctx);
    zrt_sha1_update(&ctx, key, key_len);
    zrt_sha1_update(&ctx, (const uint8_t *)guid, sizeof guid - 1u);
    zrt_sha1_final(&ctx, digest);
    zrt_base64_encode(digest, sizeof digest, out);
    return 1;
}

zstr zrt_ws_accept_key(zstr key) {
    static _Thread_local char accept_buf[32];
    zstr out;
    out.ptr = NULL;
    out.len = 0u;
    if (key.ptr == NULL || key.len == 0u || key.len > 1024u) return out;
    if (!zrt_ws_compute_accept(key.ptr, key.len, accept_buf)) return out;
    out.ptr = (const uint8_t *)accept_buf;
    out.len = strlen(accept_buf);
    return out;
}

/* --- upgrade handshake -------------------------------------------------- */

/* Builds the 101 handshake response into `out` (used by the blocking
 * take_conn path and by the epoll pending-output queue). */
static int zrt_http_build_ws_101(struct zrt_http_request *req, struct zrt_http_response *res,
                                 char *out, size_t cap, size_t *hlen_out) {
    const zrt_http_header *key;
    char accept[64];
    size_t hlen = 0u;
    size_t i;
    int user_upgrade = 0;
    int user_conn = 0;
    int user_accept = 0;

    if (req == NULL || res == NULL || out == NULL) return 0;
    key = zrt_http_req_find_header(req, "sec-websocket-key");
    if (key == NULL) return 0;
    if (!zrt_ws_compute_accept(key->value, key->value_len, accept)) return 0;
    for (i = 0; i < res->header_count; i++) {
        const zrt_http_res_hdr *h = &res->headers[i];
        if (zrt_http_ieq(h->name, h->name_len, "upgrade")) user_upgrade = 1;
        else if (zrt_http_ieq(h->name, h->name_len, "connection")) user_conn = 1;
        else if (zrt_http_ieq(h->name, h->name_len, "sec-websocket-accept")) user_accept = 1;
    }

#define ZRT_WS_PUT(...)                                                             \
    do {                                                                            \
        int _n = snprintf(out + hlen, cap - hlen, __VA_ARGS__);                     \
        if (_n < 0 || (size_t)_n >= cap - hlen) return 0;                           \
        hlen += (size_t)_n;                                                         \
    } while (0)

    ZRT_WS_PUT("HTTP/1.1 101 Switching Protocols\r\n");
    if (!user_upgrade) ZRT_WS_PUT("Upgrade: websocket\r\n");
    if (!user_conn) ZRT_WS_PUT("Connection: Upgrade\r\n");
    if (!user_accept) ZRT_WS_PUT("Sec-WebSocket-Accept: %s\r\n", accept);
    for (i = 0; i < res->header_count; i++) {
        const zrt_http_res_hdr *h = &res->headers[i];
        /* M2-24 fix: user-provided Upgrade/Connection/Sec-WebSocket-Accept must
         * be emitted. They are emitted exactly once: the automatic headers
         * above are suppressed when the same name is present (user_* flags),
         * so the caller controls those three values without duplication. */
        ZRT_WS_PUT("%.*s: %.*s\r\n", (int)h->name_len, (const char *)h->name,
                   (int)h->value_len, (const char *)h->value);
    }
    ZRT_WS_PUT("\r\n");
#undef ZRT_WS_PUT
    *hlen_out = hlen;
    return 1;
}

static int zrt_http_write_ws_101(int fd, struct zrt_http_request *req,
                                 struct zrt_http_response *res) {
    char hdr[2048];
    size_t hlen = 0u;
    if (!zrt_http_build_ws_101(req, res, hdr, sizeof hdr, &hlen)) return 0;
    return zrt_http_send_all(fd, hdr, hlen);
}

int32_t zrt_http_res_upgrade_ws(uint64_t res_h) {
    zrt_http_response *res = zrt_http_res_ptr(res_h);
    if (res == NULL || res->request == NULL) return ZRT_ERR_WS_PROTOCOL;
    if (res->request->version != 11) return ZRT_ERR_WS_PROTOCOL;
    if (zrt_http_req_find_header(res->request, "sec-websocket-key") == NULL) {
        return ZRT_ERR_WS_PROTOCOL;
    }
    res->upgrade_ws = 1;
    return 0;
}

int64_t zrt_http_req_take_conn(uint64_t req_h) {
    zrt_http_request *req = zrt_http_req_ptr(req_h);
    if (req == NULL) return (int64_t)ZRT_ERR_HTTP_INVALID;
    if (req->response == NULL || !req->response->upgrade_ws) {
        return (int64_t)ZRT_ERR_WS_PROTOCOL;
    }
    if (req->fd < 0) return (int64_t)ZRT_ERR_WS_IO;
    if (req->conn_taken) return req->fd;
    /* M3-2/M3-5 epoll mode: the owning reactor owns readiness; the WebSocket
     * handler uses blocking I/O, so detach from epoll and restore blocking. */
    if (req->srv != NULL && req->srv->epoll_mode) {
        (void)zrt_http_ep_detach_conn(req);
    }
    if (!zrt_http_write_ws_101((int)req->fd, req, req->response)) {
        return (int64_t)ZRT_ERR_WS_IO;
    }
    req->conn_taken = 1;
    return req->fd;
}

/* --- frames ------------------------------------------------------------- */

/* 1 = ok, 0 = EOF (*eof set) or I/O error. */
static int zrt_ws_recv_exact(int fd, uint8_t *dst, size_t n, int *eof) {
    size_t got = 0u;
    *eof = 0;
    while (got < n) {
        ssize_t r = recv(fd, dst + got, n - got, 0);
        if (r < 0) {
            if (errno == EINTR) continue;
            return 0;
        }
        if (r == 0) {
            *eof = 1;
            return 0;
        }
        got += (size_t)r;
    }
    return 1;
}

int64_t zrt_ws_send(int64_t fd, int32_t opcode, uint8_t *payload, size_t len) {
    uint8_t hdr[10];
    size_t hn = 2u;
    struct iovec iov[2];
    int iovcnt = 1;

    if (fd < 0 || fd > (int64_t)INT32_MAX || (payload == NULL && len != 0u)) {
        return (int64_t)ZRT_ERR_WS_IO;
    }
    if (!(opcode == 0 || opcode == 1 || opcode == 2 || opcode == 8 || opcode == 9 ||
          opcode == 10)) {
        return (int64_t)ZRT_ERR_WS_PROTOCOL;
    }
    if (len > (size_t)ZRT_WS_MAX_PAYLOAD) return (int64_t)ZRT_ERR_WS_TOOBIG;
    if (opcode >= 8 && len > 125u) return (int64_t)ZRT_ERR_WS_PROTOCOL;
    hdr[0] = (uint8_t)(0x80u | (uint8_t)opcode);
    if (len <= 125u) {
        hdr[1] = (uint8_t)len;
    } else if (len <= 65535u) {
        hdr[1] = (uint8_t)126u;
        hdr[2] = (uint8_t)((len >> 8) & 0xFFu);
        hdr[3] = (uint8_t)(len & 0xFFu);
        hn = 4u;
    } else {
        unsigned i;
        hdr[1] = (uint8_t)127u;
        for (i = 0; i < 8u; i++) {
            hdr[2u + i] = (uint8_t)(((uint64_t)len >> (56u - 8u * i)) & 0xFFu);
        }
        hn = 10u;
    }
    iov[0].iov_base = hdr;
    iov[0].iov_len = hn;
    if (len > 0u) {
        iov[1].iov_base = payload;
        iov[1].iov_len = len;
        iovcnt = 2;
    }
    if (!zrt_http_sendv_all((int)fd, iov, iovcnt)) return (int64_t)ZRT_ERR_WS_IO;
    return (int64_t)len;
}

int64_t zrt_ws_recv(int64_t fd, uint8_t *buf, size_t cap, int32_t *opcode) {
    uint8_t hdr[2];
    uint8_t ext[8];
    uint8_t mask[4];
    uint64_t len;
    int eof = 0;
    int fin;
    int opc;
    int masked;
    size_t i;

    if (opcode != NULL) *opcode = 0;
    if (fd < 0 || fd > (int64_t)INT32_MAX || opcode == NULL ||
        (buf == NULL && cap != 0u)) {
        return (int64_t)ZRT_ERR_WS_IO;
    }
    if (!zrt_ws_recv_exact((int)fd, hdr, 2u, &eof)) {
        return eof ? (int64_t)ZRT_ERR_WS_CLOSED : (int64_t)ZRT_ERR_WS_IO;
    }
    fin = (hdr[0] & 0x80u) != 0u;
    if ((hdr[0] & 0x70u) != 0u) return (int64_t)ZRT_ERR_WS_PROTOCOL; /* RSV bits */
    opc = (int)hdr[0] & 0x0F;
    masked = (hdr[1] & 0x80u) != 0u;
    len = (uint64_t)(hdr[1] & 0x7Fu);
    if (!masked) return (int64_t)ZRT_ERR_WS_PROTOCOL; /* client MUST mask */
    if (len == 126u) {
        if (!zrt_ws_recv_exact((int)fd, ext, 2u, &eof)) {
            return eof ? (int64_t)ZRT_ERR_WS_CLOSED : (int64_t)ZRT_ERR_WS_IO;
        }
        len = ((uint64_t)ext[0] << 8) | (uint64_t)ext[1];
        if (len < 126u) return (int64_t)ZRT_ERR_WS_PROTOCOL; /* non-minimal */
    } else if (len == 127u) {
        if (!zrt_ws_recv_exact((int)fd, ext, 8u, &eof)) {
            return eof ? (int64_t)ZRT_ERR_WS_CLOSED : (int64_t)ZRT_ERR_WS_IO;
        }
        if ((ext[0] & 0x80u) != 0u) return (int64_t)ZRT_ERR_WS_PROTOCOL;
        len = 0u;
        for (i = 0; i < 8u; i++) len = (len << 8) | (uint64_t)ext[i];
    }
    if (!(opc == 0 || opc == 1 || opc == 2 || opc == 8 || opc == 9 || opc == 10)) {
        return (int64_t)ZRT_ERR_WS_PROTOCOL;
    }
    if (!fin || opc == 0) return (int64_t)ZRT_ERR_WS_PROTOCOL; /* no fragmentation */
    if (opc >= 8 && len > 125u) return (int64_t)ZRT_ERR_WS_PROTOCOL;
    if (len > (uint64_t)ZRT_WS_MAX_PAYLOAD) return (int64_t)ZRT_ERR_WS_TOOBIG;
    if (len > (uint64_t)cap) return (int64_t)ZRT_ERR_WS_TOOBIG;
    if (!zrt_ws_recv_exact((int)fd, mask, 4u, &eof)) {
        return eof ? (int64_t)ZRT_ERR_WS_CLOSED : (int64_t)ZRT_ERR_WS_IO;
    }
    if (len > 0u) {
        if (!zrt_ws_recv_exact((int)fd, buf, (size_t)len, &eof)) {
            return eof ? (int64_t)ZRT_ERR_WS_CLOSED : (int64_t)ZRT_ERR_WS_IO;
        }
        for (i = 0; i < (size_t)len; i++) buf[i] = (uint8_t)(buf[i] ^ mask[i & 3u]);
    }
    *opcode = (int32_t)opc;
    if (opc == 8) {
        /* Echo the close frame (RFC 6455 §5.5.1), then report CLOSED; the
         * caller still owns the fd and must close it once. */
        (void)zrt_ws_send(fd, 8, buf, (size_t)len);
        return (int64_t)ZRT_ERR_WS_CLOSED;
    }
    return (int64_t)len;
}

int32_t zrt_ws_close(int64_t fd, int32_t code) {
    uint8_t payload[2];
    if (fd < 0 || fd > (int64_t)INT32_MAX || code < 0 || code > 65535) {
        return ZRT_ERR_WS_IO;
    }
    payload[0] = (uint8_t)((code >> 8) & 0xFF);
    payload[1] = (uint8_t)(code & 0xFF);
    (void)zrt_ws_send(fd, 8, payload, 2u);
    if (close((int)fd) != 0) return ZRT_ERR_WS_IO;
    return 0;
}


/* ------------------------------------------------------------------------- */
/* Generic TCP server: listen/accept (M2-26, FastCGI/custom protocols)       */
/* ------------------------------------------------------------------------- */

int64_t zrt_tcp_listen(zstr host, uint16_t port) {
    char host_c[ZRT_NET_HOST_MAX];
    char service[16];
    struct addrinfo hints;
    struct addrinfo *res = NULL;
    struct addrinfo *ai;
    int64_t result = (int64_t)ZRT_ERR_NET_LISTEN;
    int have_host = host.ptr != NULL && host.len > 0u;
    size_t i;

    if (host.len >= sizeof host_c) return (int64_t)ZRT_ERR_NET_INVALID;
    if (host.len > 0u && host.ptr == NULL) return (int64_t)ZRT_ERR_NET_INVALID;
    if (have_host) {
        for (i = 0; i < host.len; i++) {
            if (host.ptr[i] == 0u) return (int64_t)ZRT_ERR_NET_INVALID;
        }
        memcpy(host_c, host.ptr, host.len);
        host_c[host.len] = 0;
    }
    (void)snprintf(service, sizeof service, "%u", (unsigned)port);

    memset(&hints, 0, sizeof hints);
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_protocol = IPPROTO_TCP;
    hints.ai_flags = AI_PASSIVE;
    if (getaddrinfo(have_host ? host_c : NULL, service, &hints, &res) != 0) {
        return (int64_t)ZRT_ERR_NET_RESOLVE;
    }
    for (ai = res; ai != NULL; ai = ai->ai_next) {
        int one = 1;
        int s = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
        if (s < 0) {
            result = (int64_t)ZRT_ERR_NET_IO;
            continue;
        }
        (void)setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
        if (bind(s, ai->ai_addr, ai->ai_addrlen) != 0) {
            result = (int64_t)ZRT_ERR_NET_LISTEN;
            (void)close(s);
            continue;
        }
        if (listen(s, ZRT_TCP_BACKLOG) != 0) {
            result = (int64_t)ZRT_ERR_NET_LISTEN;
            (void)close(s);
            continue;
        }
        freeaddrinfo(res);
        return (int64_t)s;
    }
    freeaddrinfo(res);
    return result;
}

int64_t zrt_tcp_accept(int64_t listen_fd) {
    uint64_t deadline;
    if (!zrt_net_fd_ok(listen_fd)) return (int64_t)ZRT_ERR_NET_INVALID;
    deadline = zrt_now_ns() + (uint64_t)ZRT_NET_ACCEPT_MS * 1000000ull;
    for (;;) {
        struct pollfd pfd;
        uint64_t now = zrt_now_ns();
        int remaining;
        int pr;
        int cancel;
        if (now >= deadline) return (int64_t)ZRT_ERR_NET_TIMEOUT;
        remaining = (int)((deadline - now) / 1000000ull);
        if (remaining <= 0) remaining = 1;
        if (remaining > 100) remaining = 100; /* 100 ms slices: cancellation */
        pfd.fd = (int)listen_fd;
        pfd.events = POLLIN;
        pfd.revents = 0;
        pr = poll(&pfd, 1, remaining);
        if (pr < 0) {
            if (errno == EINTR) continue;
            return (int64_t)ZRT_ERR_NET_IO;
        }
        if (pr == 0) {
            cancel = zrt_check_cancelled();
            if (cancel != 0) return (int64_t)cancel;
            continue;
        }
        {
            int fd = accept((int)listen_fd, NULL, NULL);
            if (fd < 0) {
                if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) continue;
                return (int64_t)ZRT_ERR_NET_IO;
            }
            (void)zrt_net_configure(fd, ZRT_NET_DEFAULT_MS);
            return (int64_t)fd;
        }
    }
}

int32_t zrt_tcp_listen_close(int64_t listen_fd) {
    if (!zrt_net_fd_ok(listen_fd)) return ZRT_ERR_NET_INVALID;
    if (close((int)listen_fd) != 0) return ZRT_ERR_NET_IO;
    return 0;
}

int32_t zrt_tcp_listen_port(int64_t listen_fd) {
    struct sockaddr_storage ss;
    socklen_t slen = (socklen_t)sizeof ss;
    if (!zrt_net_fd_ok(listen_fd)) return -1;
    memset(&ss, 0, sizeof ss);
    if (getsockname((int)listen_fd, (struct sockaddr *)&ss, &slen) != 0) return -1;
    if (ss.ss_family == AF_INET) {
        const struct sockaddr_in *sin = (const struct sockaddr_in *)(const void *)&ss;
        return (int32_t)ntohs(sin->sin_port);
    }
    if (ss.ss_family == AF_INET6) {
        const struct sockaddr_in6 *sin6 = (const struct sockaddr_in6 *)(const void *)&ss;
        return (int32_t)ntohs(sin6->sin6_port);
    }
    return -1;
}


/* ------------------------------------------------------------------------- */
/* Cryptographic random bytes (M3-1, §18.2/§14.1)                            */
/* ------------------------------------------------------------------------- */

/* Fill up to `len` bytes with OS entropy via getrandom(2). Returns 1 when the
 * whole buffer was filled; *filled reports the progress either way. EINTR is
 * retried, short reads are looped. On ENOSYS/EAGAIN/EPERM the caller falls
 * back to /dev/urandom. */
static int zrt_rand_fill_getrandom(uint8_t *buf, size_t len, size_t *filled) {
    size_t got = 0u;
    while (got < len) {
        /* getrandom(2) wrapper (glibc >= 2.25, musl >= 1.1.20; Zig bundles both
         * headers, so it also works for static musl builds). flags = 0 blocks
         * until the kernel CSPRNG is initialized. */
        ssize_t rc = getrandom((void *)(buf + got), len - got, 0u);
        if (rc < 0) {
            if (errno == EINTR) continue;
            break; /* ENOSYS etc: fall back to /dev/urandom */
        }
        if (rc == 0) break;
        got += (size_t)rc;
    }
    *filled = got;
    return got == len;
}

/* Fallback: non-blocking /dev/urandom read loop with EINTR retry. */
static int zrt_rand_fill_urandom(uint8_t *buf, size_t len) {
    int fd;
    size_t got = 0u;
    if (len == 0u) return 1;
    fd = open("/dev/urandom", O_RDONLY | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) return 0;
    while (got < len) {
        ssize_t r = read(fd, buf + got, len - got);
        if (r < 0) {
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                (void)zrt_sleep_ns(1000000ull); /* 1 ms, then retry */
                continue;
            }
            (void)close(fd);
            return 0;
        }
        if (r == 0) {
            (void)close(fd);
            return 0;
        }
        got += (size_t)r;
    }
    (void)close(fd);
    return 1;
}

int32_t zrt_random_bytes(uint8_t *buf, size_t len) {
    size_t filled = 0u;
    if (buf == NULL) return len == 0u ? 0 : ZRT_ERR_RAND_INVALID;
    if (len == 0u) return 0;
    if (zrt_rand_fill_getrandom(buf, len, &filled)) return 0;
    if (!zrt_rand_fill_urandom(buf + filled, len - filled)) return ZRT_ERR_RAND_IO;
    return 0;
}


/* ========================================================================= */
/* M3-2: epoll reactor (default HTTP server path)                            */
/* ========================================================================= */
/* Architecture:
 *   - the thread calling zrt_http_server_run() is the reactor: non-blocking
 *     listener + all connections registered with epoll (EPOLLONESHOT);
 *   - the reactor parses complete HTTP requests with a non-blocking state
 *     machine (same limits as the blocking parser: line 8 KiB, header 8 KiB,
 *     headers 32 KiB / 100, body 1 MiB, chunked decoding);
 *   - a complete request is posted to a bounded queue; a fixed worker pool
 *     calls the existing synchronous handler and writes the response (the fd
 *     is switched to blocking just for the write, with SO_SNDTIMEO = 5 s);
 *   - keep-alive connections return to the reactor (never bound to a worker);
 *   - idle connections are closed after 5 s; mid-request stalls after 5 s get
 *     a 408; the request queue is bounded and overflows answer 503;
 *   - graceful stop drains queued requests, joins workers, closes everything.
 *
 * Fallback: compile with -DZRT_HTTP_LEGACY, or run with the environment
 * variable ZRT_HTTP_LEGACY=1, or if epoll/eventfd cannot be created at runtime,
 * to use the old blocking accept+worker implementation (zrt_http_server_run_legacy).
 */

#if !defined(ZRT_HTTP_LEGACY)

#define ZRT_EPOLL_FALLBACK (-2147483647)
#define ZRT_EP_MAX_CONNS 4096
#define ZRT_EP_QUEUE_FLOOR 512
#define ZRT_EP_QUEUE_MAX 16384 /* M3-13: allows a 10k-request burst */
                            /* (internal metric = queue_cap*8, clamped here) */
#define ZRT_EP_EVENTS 256
#define ZRT_EP_IDLE_NS (5ull * 1000000000ull) /* legacy default, env overrides */
#define ZRT_EP_WRITE_DEADLINE_NS (5ull * 1000000000ull)
#define ZRT_EP_READ_DEADLINE_NS (5ull * 1000000000ull)
#define ZRT_EP_QUEUE_WAIT_MS 100
#define ZRT_EP_MAX_KEEPALIVE_REQUESTS 100u
#define ZRT_EP_REQ_BUF_MAX                                                              \
    ((size_t)ZRT_HTTP_MAX_BODY + (size_t)ZRT_HTTP_MAX_HEADERS_TOTAL +                    \
     2u * (size_t)ZRT_HTTP_MAX_LINE + 4096u)

enum {
    ZRT_EP_STATE_IDLE = 0,
    ZRT_EP_STATE_QUEUED = 1,
    ZRT_EP_STATE_PROCESSING = 2,
    ZRT_EP_STATE_DONE_KEEP = 3,
    ZRT_EP_STATE_DONE_CLOSE = 4,
    ZRT_EP_STATE_DETACHED = 5,
    ZRT_EP_STATE_WAIT_WRITE = 6
};

enum {
    ZRT_EP_PHASE_REQ_LINE = 0,
    ZRT_EP_PHASE_HEADERS = 1,
    ZRT_EP_PHASE_BODY = 2,
    ZRT_EP_PHASE_CHUNK_SIZE = 3,
    ZRT_EP_PHASE_CHUNK_DATA = 4,
    ZRT_EP_PHASE_CHUNK_CRLF = 5,
    ZRT_EP_PHASE_TRAILERS = 6
};

struct zrt_http_ep_conn {
    int fd;
    int state;
    size_t reactor; /* owning reactor index (M3-5) */
    uint64_t deadline_ns;
    unsigned serviced;
    uint8_t *buf;
    size_t len;
    size_t cap;
    size_t scan;
    int phase;
    size_t hdr_bytes;
    size_t hdr_count;
    size_t body_remaining;
    size_t body_start;
    int chunked;
    /* M3-3: pending response bytes drained by the reactor via EPOLLOUT. */
    uint8_t *out;
    size_t out_len;
    size_t out_off;
    int write_keep;
    uint8_t *chunk_body;
    size_t chunk_len;
    size_t chunk_cap;
    zrt_http_request req;
    zrt_http_ep_conn *prev;
    zrt_http_ep_conn *next;
    zrt_http_ep_conn *done_next;
};

struct zrt_http_ep_req {
    zrt_http_ep_conn *conn;
};

/* --- small helpers ------------------------------------------------------ */

static int zrt_http_ep_set_blocking(int fd, int blocking) {
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0) return 0;
    if (blocking) {
        flags &= ~O_NONBLOCK;
    } else {
        flags |= O_NONBLOCK;
    }
    return fcntl(fd, F_SETFL, flags) == 0;
}

static void zrt_http_epoll_wake(struct zrt_http_server *srv, size_t reactor) {
    if (srv == NULL || reactor >= ZRT_HTTP_MAX_REACTORS) return;
    if (srv->reactors[reactor].wake_fd >= 0) {
        uint64_t one = 1u;
        (void)write(srv->reactors[reactor].wake_fd, &one, sizeof one);
    }
}

/* Best-effort non-blocking error response from the reactor thread. */
static void zrt_http_ep_send_simple(int fd, int status) {
    char buf[192];
    int n = snprintf(buf, sizeof buf,
                     "HTTP/1.1 %d %s\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                     status, zrt_http_reason(status));
    if (n > 0) {
        size_t off = 0u;
        while (off < (size_t)n) {
            ssize_t w = send(fd, buf + off, (size_t)n - off, MSG_NOSIGNAL | MSG_DONTWAIT);
            if (w <= 0) break;
            off += (size_t)w;
        }
    }
}

static void zrt_http_ep_conn_free(zrt_http_ep_conn *c, int close_fd) {
    if (c == NULL) return;
    if (close_fd && c->fd >= 0) (void)close(c->fd);
    free(c->buf);
    free(c->chunk_body);
    free(c->out);
    free(c);
}

/* Each connection list is owned by its reactor thread only (no lock needed). */
static void zrt_http_ep_conn_link(struct zrt_http_server *srv, zrt_http_ep_conn *c) {
    zrt_http_reactor *r = &srv->reactors[c->reactor];
    c->prev = NULL;
    c->next = r->conns;
    if (r->conns != NULL) r->conns->prev = c;
    r->conns = c;
    r->conn_count += 1u;
    __atomic_fetch_add(&srv->live_conns, 1u, __ATOMIC_RELAXED);
}

static void zrt_http_ep_conn_unlink(struct zrt_http_server *srv, zrt_http_ep_conn *c) {
    zrt_http_reactor *r = &srv->reactors[c->reactor];
    if (c->prev != NULL) {
        c->prev->next = c->next;
    } else {
        r->conns = c->next;
    }
    if (c->next != NULL) c->next->prev = c->prev;
    c->prev = NULL;
    c->next = NULL;
    if (r->conn_count > 0u) r->conn_count -= 1u;
    __atomic_sub_fetch(&srv->live_conns, 1u, __ATOMIC_RELAXED);
}

static void zrt_http_ep_remove(struct zrt_http_server *srv, zrt_http_ep_conn *c, int close_fd) {
    zrt_http_ep_conn_unlink(srv, c);
    if (close_fd && c->fd >= 0) {
        __atomic_fetch_add(&srv->closed, 1u, __ATOMIC_RELAXED);
    }
    zrt_http_ep_conn_free(c, close_fd);
}

/* --- non-blocking request parser ---------------------------------------- */

/* 1 = line, 0 = need more data, -1 = line too long. */
static int zrt_http_ep_take_line(zrt_http_ep_conn *c, size_t *start, size_t *len) {
    size_t i;
    for (i = c->scan; i < c->len; i++) {
        if (c->buf[i] == (uint8_t)'\n') {
            size_t st = c->scan;
            size_t ln = i - st;
            c->scan = i + 1u;
            if (ln > 0u && c->buf[st + ln - 1u] == (uint8_t)'\r') ln -= 1u;
            *start = st;
            *len = ln;
            return 1;
        }
    }
    if (c->len - c->scan > (size_t)ZRT_HTTP_MAX_LINE) return -1;
    return 0;
}

static int zrt_http_ep_complete(zrt_http_ep_conn *c) {
    const zrt_http_header *conn = zrt_http_req_find_header(&c->req, "connection");
    int keep = c->req.version == 11 ? 1 : 0;
    if (conn != NULL) {
        if (zrt_http_icontains(conn->value, conn->value_len, "close")) {
            keep = 0;
        } else if (c->req.version == 10 &&
                   zrt_http_icontains(conn->value, conn->value_len, "keep-alive")) {
            keep = 1;
        }
    }
    if (c->serviced >= ZRT_EP_MAX_KEEPALIVE_REQUESTS) keep = 0;
    c->req.keep_alive = keep;
    if (c->chunked) {
        c->req.body = c->chunk_body;
        c->req.body_len = c->chunk_len;
    }
    c->phase = ZRT_EP_PHASE_REQ_LINE;
    return 1;
}

/* 1 = complete request, 0 = need more data, negative = HTTP status to send. */
static int zrt_http_ep_parse(zrt_http_ep_conn *c) {
    for (;;) {
        switch (c->phase) {
            case ZRT_EP_PHASE_REQ_LINE: {
                size_t st = 0u;
                size_t ln = 0u;
                size_t sp1 = 0u;
                size_t sp2 = 0u;
                size_t i;
                int r = zrt_http_ep_take_line(c, &st, &ln);
                if (r == 0) return 0;
                if (r < 0) return -431;
                if (ln > (size_t)ZRT_HTTP_MAX_LINE) return -431;
                if (ln == 0u) { /* tolerate a couple of leading blank lines */
                    c->hdr_count += 1u;
                    if (c->hdr_count > 2u) return -400;
                    continue;
                }
                while (sp1 < ln && c->buf[st + sp1] != (uint8_t)' ') sp1 += 1u;
                if (sp1 == 0u || sp1 >= ln) return -400;
                sp2 = sp1 + 1u;
                while (sp2 < ln && c->buf[st + sp2] != (uint8_t)' ') sp2 += 1u;
                if (sp2 >= ln) return -400;
                c->req.method = c->buf + st;
                c->req.method_len = sp1;
                c->req.path = c->buf + st + sp1 + 1u;
                c->req.path_len = sp2 - sp1 - 1u;
                if (c->req.path_len == 0u || c->req.path[0] != (uint8_t)'/') return -400;
                for (i = 0; i < c->req.method_len; i++) {
                    if (!zrt_http_is_token_char(c->req.method[i])) return -400;
                }
                {
                    const uint8_t *ver = c->buf + st + sp2 + 1u;
                    size_t vn = ln - sp2 - 1u;
                    if (vn != 8u || memcmp(ver, "HTTP/1.", 7u) != 0) return -400;
                    if (ver[7] == (uint8_t)'1') {
                        c->req.version = 11;
                    } else if (ver[7] == (uint8_t)'0') {
                        c->req.version = 10;
                    } else {
                        return -400;
                    }
                }
                for (i = 0; i < c->req.path_len; i++) {
                    if (c->req.path[i] == (uint8_t)'?') {
                        c->req.query = c->req.path + i + 1u;
                        c->req.query_len = c->req.path_len - i - 1u;
                        c->req.path_len = i;
                        break;
                    }
                }
                if (c->req.method_len == 4u && memcmp(c->req.method, "HEAD", 4u) == 0) {
                    c->req.is_head = 1;
                }
                c->phase = ZRT_EP_PHASE_HEADERS;
                c->hdr_bytes = 0u;
                c->hdr_count = 0u;
                break;
            }
            case ZRT_EP_PHASE_HEADERS: {
                size_t st = 0u;
                size_t ln = 0u;
                size_t colon = 0u;
                size_t vstart;
                size_t vend;
                size_t i;
                int r = zrt_http_ep_take_line(c, &st, &ln);
                if (r == 0) return 0;
                if (r < 0) return -431;
                if (ln > (size_t)ZRT_HTTP_MAX_LINE) return -431;
                if (ln == 0u) {
                    const zrt_http_header *te;
                    const zrt_http_header *cl;
                    te = zrt_http_req_find_header(&c->req, "transfer-encoding");
                    cl = zrt_http_req_find_header(&c->req, "content-length");
                    if (te != NULL && zrt_http_icontains(te->value, te->value_len, "chunked")) {
                        c->chunked = 1;
                        c->phase = ZRT_EP_PHASE_CHUNK_SIZE;
                        c->body_remaining = 0u;
                        break;
                    }
                    if (cl != NULL) {
                        size_t want = 0u;
                        size_t k;
                        if (!zrt_http_parse_dec(cl->value, cl->value_len, &want)) return -400;
                        for (k = 0; k < c->req.header_count; k++) {
                            if (&c->req.headers[k] == cl) continue;
                            if (zrt_http_ieq(c->req.headers[k].name, c->req.headers[k].name_len,
                                             "content-length")) {
                                size_t other = 0u;
                                if (!zrt_http_parse_dec(c->req.headers[k].value,
                                                        c->req.headers[k].value_len, &other)) {
                                    return -400;
                                }
                                if (other != want) return -400;
                            }
                        }
                        if (want > (size_t)ZRT_HTTP_MAX_BODY) return -413;
                        c->req.body_len = want;
                        c->body_start = c->scan;
                        c->body_remaining = want;
                        if (want == 0u) {
                            c->req.body = NULL;
                            return zrt_http_ep_complete(c);
                        }
                        c->phase = ZRT_EP_PHASE_BODY;
                        break;
                    }
                    return zrt_http_ep_complete(c);
                }
                c->hdr_bytes += ln + 2u;
                if (c->hdr_bytes > (size_t)ZRT_HTTP_MAX_HEADERS_TOTAL) return -431;
                if (c->hdr_count >= (size_t)ZRT_HTTP_MAX_HEADERS) return -431;
                while (colon < ln && c->buf[st + colon] != (uint8_t)':') colon += 1u;
                if (colon == 0u || colon >= ln) return -400;
                for (i = 0; i < colon; i++) {
                    if (!zrt_http_is_token_char(c->buf[st + i])) return -400;
                }
                vstart = colon + 1u;
                while (vstart < ln &&
                       (c->buf[st + vstart] == (uint8_t)' ' ||
                        c->buf[st + vstart] == (uint8_t)'\t')) {
                    vstart += 1u;
                }
                vend = ln;
                while (vend > vstart &&
                       (c->buf[st + vend - 1u] == (uint8_t)' ' ||
                        c->buf[st + vend - 1u] == (uint8_t)'\t')) {
                    vend -= 1u;
                }
                c->req.headers[c->req.header_count].name = c->buf + st;
                c->req.headers[c->req.header_count].name_len = colon;
                c->req.headers[c->req.header_count].value = c->buf + st + vstart;
                c->req.headers[c->req.header_count].value_len = vend - vstart;
                c->req.header_count += 1u;
                c->hdr_count += 1u;
                break;
            }
            case ZRT_EP_PHASE_BODY: {
                size_t avail = c->len - c->scan;
                if (avail < c->body_remaining) return 0;
                c->req.body = c->buf + c->body_start;
                c->req.body_len = c->body_remaining;
                c->scan = c->body_start + c->body_remaining;
                return zrt_http_ep_complete(c);
            }
            case ZRT_EP_PHASE_CHUNK_SIZE: {
                size_t st = 0u;
                size_t ln = 0u;
                size_t hex_len;
                size_t hs = 0u;
                size_t semi;
                size_t chunk = 0u;
                int r = zrt_http_ep_take_line(c, &st, &ln);
                uint8_t *grown;
                if (r == 0) return 0;
                if (r < 0) return -431;
                if (ln > (size_t)ZRT_HTTP_MAX_LINE) return -431;
                hex_len = ln;
                for (semi = 0; semi < ln; semi++) {
                    if (c->buf[st + semi] == (uint8_t)';') {
                        hex_len = semi;
                        break;
                    }
                }
                while (hex_len > 0u && (c->buf[st + hex_len - 1u] == (uint8_t)' ' ||
                                        c->buf[st + hex_len - 1u] == (uint8_t)'\t')) {
                    hex_len -= 1u;
                }
                while (hs < hex_len && (c->buf[st + hs] == (uint8_t)' ' ||
                                        c->buf[st + hs] == (uint8_t)'\t')) {
                    hs += 1u;
                }
                if (!zrt_http_parse_hex(c->buf + st + hs, hex_len - hs, &chunk)) return -400;
                if (chunk == 0u) {
                    c->phase = ZRT_EP_PHASE_TRAILERS;
                    c->hdr_bytes = 0u;
                    break;
                }
                if (chunk > (size_t)ZRT_HTTP_MAX_BODY ||
                    c->chunk_len > (size_t)ZRT_HTTP_MAX_BODY - chunk) {
                    return -413;
                }
                if (c->chunk_len + chunk > c->chunk_cap) {
                    size_t ncap = c->chunk_cap == 0u ? 4096u : c->chunk_cap;
                    while (ncap < c->chunk_len + chunk) ncap *= 2u;
                    grown = (uint8_t *)realloc(c->chunk_body, ncap);
                    if (grown == NULL) return -400;
                    c->chunk_body = grown;
                    c->chunk_cap = ncap;
                }
                c->body_remaining = chunk;
                c->phase = ZRT_EP_PHASE_CHUNK_DATA;
                break;
            }
            case ZRT_EP_PHASE_CHUNK_DATA: {
                size_t avail = c->len - c->scan;
                size_t take = avail < c->body_remaining ? avail : c->body_remaining;
                memcpy(c->chunk_body + c->chunk_len, c->buf + c->scan, take);
                c->chunk_len += take;
                c->scan += take;
                c->body_remaining -= take;
                if (c->body_remaining > 0u) return 0;
                c->phase = ZRT_EP_PHASE_CHUNK_CRLF;
                c->body_remaining = 2u;
                break;
            }
            case ZRT_EP_PHASE_CHUNK_CRLF: {
                if (c->len - c->scan < 2u) return 0;
                if (c->buf[c->scan] != (uint8_t)'\r' || c->buf[c->scan + 1u] != (uint8_t)'\n') {
                    return -400;
                }
                c->scan += 2u;
                c->body_remaining = 0u;
                c->phase = ZRT_EP_PHASE_CHUNK_SIZE;
                break;
            }
            case ZRT_EP_PHASE_TRAILERS: {
                size_t st = 0u;
                size_t ln = 0u;
                int r = zrt_http_ep_take_line(c, &st, &ln);
                (void)st;
                if (r == 0) return 0;
                if (r < 0) return -431;
                if (ln == 0u) return zrt_http_ep_complete(c);
                c->hdr_bytes += ln + 2u;
                if (c->hdr_bytes > (size_t)ZRT_HTTP_MAX_HEADERS_TOTAL) return -431;
                break;
            }
            default:
                return -400;
        }
    }
}

/* --- bounded request queue ---------------------------------------------- */

/* 1 = queued, 0 = queue full (503), -1 = stopping. */
static int zrt_http_ep_enqueue(struct zrt_http_server *srv, zrt_http_ep_conn *c) {
    zrt_http_ep_req *entry = (zrt_http_ep_req *)malloc(sizeof *entry);
    if (entry == NULL) return 0;
    entry->conn = c;
    pthread_mutex_lock(&srv->ep_mu);
    if (zrt_http_stop_requested(srv)) {
        pthread_mutex_unlock(&srv->ep_mu);
        free(entry);
        return -1;
    }
    if (srv->ep_queue_len >= srv->ep_queue_cap) {
        pthread_mutex_unlock(&srv->ep_mu);
        free(entry);
        return 0;
    }
    {
        int tail = (srv->ep_queue_head + srv->ep_queue_len) % srv->ep_queue_cap;
        srv->ep_queue[tail] = entry;
        srv->ep_queue_len += 1;
    }
    __atomic_store_n(&c->state, ZRT_EP_STATE_QUEUED, __ATOMIC_SEQ_CST);
    (void)pthread_cond_signal(&srv->ep_cond);
    pthread_mutex_unlock(&srv->ep_mu);
    __atomic_fetch_add(&srv->requests, 1u, __ATOMIC_SEQ_CST);
    return 1;
}

/* --- reactor side: reading, accept, timeouts, completions ---------------- */

static void zrt_http_ep_handle_readable(struct zrt_http_server *srv, zrt_http_ep_conn *c);

static uint64_t zrt_http_ep_idle_ns(struct zrt_http_server *srv) {
    int ms = srv->idle_ms;
    if (ms <= 0) ms = ZRT_HTTP_IDLE_MS_DEFAULT;
    return (uint64_t)ms * 1000000ull;
}

/* Re-arm a keep-alive connection for the next request: carry leftover
 * pipelined bytes to the front, reset the parse state and re-register EPOLLIN.
 * Returns 0 when the connection was closed. */
static int zrt_http_ep_reset_idle(struct zrt_http_server *srv, zrt_http_ep_conn *c) {
    struct epoll_event ev;
    if (c->scan < c->len) {
        memmove(c->buf, c->buf + c->scan, c->len - c->scan);
        c->len -= c->scan;
    } else {
        c->len = 0u;
    }
    c->scan = 0u;
    if (c->chunk_body != NULL) {
        free(c->chunk_body);
        c->chunk_body = NULL;
    }
    c->chunk_len = 0u;
    c->chunk_cap = 0u;
    memset(&c->req, 0, sizeof c->req);
    c->phase = ZRT_EP_PHASE_REQ_LINE;
    c->hdr_bytes = 0u;
    c->hdr_count = 0u;
    c->body_remaining = 0u;
    c->body_start = 0u;
    c->chunked = 0;
    c->out_off = 0u;
    c->out_len = 0u;
    if (c->len == 0u && c->buf != NULL) {
        free(c->buf);
        c->buf = NULL;
        c->cap = 0u;
    }
    c->deadline_ns = zrt_now_ns() + zrt_http_ep_idle_ns(srv);
    __atomic_store_n(&c->state, ZRT_EP_STATE_IDLE, __ATOMIC_SEQ_CST);
    memset(&ev, 0, sizeof ev);
    ev.events = EPOLLIN | EPOLLONESHOT | EPOLLRDHUP;
    ev.data.ptr = c;
    if (epoll_ctl(srv->reactors[c->reactor].epoll_fd, EPOLL_CTL_MOD, c->fd, &ev) != 0) {
        zrt_http_ep_remove(srv, c, 1);
        return 0;
    }
    if (c->len > 0u) {
        /* pipelined request bytes left over from the previous read */
        zrt_http_ep_handle_readable(srv, c);
    }
    return 1;
}

/* Drain the per-connection pending response with non-blocking sends; returns
 * only when the buffer is empty, EAGAIN re-arms EPOLLOUT, or the conn closes. */
static void zrt_http_ep_on_writable(struct zrt_http_server *srv, zrt_http_ep_conn *c) {
    while (c->out != NULL && c->out_off < c->out_len) {
        ssize_t n = send(c->fd, c->out + c->out_off, c->out_len - c->out_off,
                         MSG_NOSIGNAL | MSG_DONTWAIT);
        if (n > 0) {
            c->out_off += (size_t)n;
            continue;
        }
        if (n < 0) {
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                struct epoll_event ev;
                memset(&ev, 0, sizeof ev);
                ev.events = EPOLLOUT | EPOLLONESHOT | EPOLLRDHUP;
                ev.data.ptr = c;
                if (epoll_ctl(srv->reactors[c->reactor].epoll_fd, EPOLL_CTL_MOD, c->fd, &ev) != 0) {
                    __atomic_fetch_add(&srv->errors, 1u, __ATOMIC_SEQ_CST);
                    zrt_http_ep_remove(srv, c, 1);
                    return;
                }
                c->deadline_ns = zrt_now_ns() + ZRT_EP_WRITE_DEADLINE_NS;
                return; /* wait for the next EPOLLOUT */
            }
            __atomic_fetch_add(&srv->errors, 1u, __ATOMIC_SEQ_CST);
            zrt_http_ep_remove(srv, c, 1);
            return;
        }
        __atomic_fetch_add(&srv->errors, 1u, __ATOMIC_SEQ_CST);
        zrt_http_ep_remove(srv, c, 1);
        return;
    }
    {
        int keep = c->write_keep;
        free(c->out);
        c->out = NULL;
        c->out_len = 0u;
        c->out_off = 0u;
        if (keep && !zrt_http_stop_requested(srv)) {
            (void)zrt_http_ep_reset_idle(srv, c);
        } else {
            zrt_http_ep_remove(srv, c, 1);
        }
    }
}

static void zrt_http_ep_handle_readable(struct zrt_http_server *srv, zrt_http_ep_conn *c) {
    for (;;) {
        int pr = zrt_http_ep_parse(c);
        if (pr == 1) {
            int qr = zrt_http_ep_enqueue(srv, c);
            if (qr == 1) return;
            if (qr == 0) {
                __atomic_fetch_add(&srv->errors, 1u, __ATOMIC_SEQ_CST);
                __atomic_fetch_add(&srv->queue_rejects, 1u, __ATOMIC_RELAXED);
                zrt_http_ep_send_simple(c->fd, 503);
            }
            zrt_http_ep_remove(srv, c, 1);
            return;
        }
        if (pr < 0) {
            int status = pr == -431 ? 431 : (pr == -413 ? 413 : 400);
            __atomic_fetch_add(&srv->errors, 1u, __ATOMIC_SEQ_CST);
            zrt_http_ep_send_simple(c->fd, status);
            zrt_http_ep_remove(srv, c, 1);
            return;
        }
        /* need more bytes */
        if (c->len == c->cap) {
            size_t ncap;
            uint8_t *grown;
            if (c->cap >= ZRT_EP_REQ_BUF_MAX) {
                __atomic_fetch_add(&srv->errors, 1u, __ATOMIC_SEQ_CST);
                zrt_http_ep_send_simple(c->fd, c->phase == ZRT_EP_PHASE_BODY ? 413 : 431);
                zrt_http_ep_remove(srv, c, 1);
                return;
            }
            ncap = c->cap == 0u ? 16384u : c->cap * 2u;
            if (ncap > ZRT_EP_REQ_BUF_MAX) ncap = ZRT_EP_REQ_BUF_MAX;
            grown = (uint8_t *)realloc(c->buf, ncap);
            if (grown == NULL) {
                zrt_http_ep_remove(srv, c, 1);
                return;
            }
            c->buf = grown;
            c->cap = ncap;
        }
        {
            ssize_t n = recv(c->fd, c->buf + c->len, c->cap - c->len, MSG_DONTWAIT);
            if (n > 0) {
                c->len += (size_t)n;
                continue;
            }
            if (n == 0) {
                if (c->len > c->scan) {
                    __atomic_fetch_add(&srv->errors, 1u, __ATOMIC_SEQ_CST);
                    zrt_http_ep_send_simple(c->fd, 400);
                }
                zrt_http_ep_remove(srv, c, 1);
                return;
            }
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                struct epoll_event ev;
                c->deadline_ns = zrt_now_ns() + ZRT_EP_READ_DEADLINE_NS;
                if (__atomic_load_n(&c->state, __ATOMIC_SEQ_CST) == ZRT_EP_STATE_IDLE) {
                    memset(&ev, 0, sizeof ev);
                    ev.events = EPOLLIN | EPOLLONESHOT | EPOLLRDHUP;
                    ev.data.ptr = c;
                    (void)epoll_ctl(srv->reactors[c->reactor].epoll_fd, EPOLL_CTL_MOD, c->fd,
                                    &ev);
                }
                return;
            }
            zrt_http_ep_remove(srv, c, 1);
            return;
        }
    }
}

static void zrt_http_ep_handle_event(struct zrt_http_server *srv, zrt_http_ep_conn *c,
                                     uint32_t events) {
    int state;
    if (c == NULL) return;
    state = __atomic_load_n(&c->state, __ATOMIC_SEQ_CST);
    if ((events & (uint32_t)(EPOLLERR | EPOLLHUP)) != 0u) {
        zrt_http_ep_remove(srv, c, 1);
        return;
    }
    if (state == ZRT_EP_STATE_WAIT_WRITE) {
        if ((events & (uint32_t)EPOLLOUT) != 0u) zrt_http_ep_on_writable(srv, c);
        return;
    }
    if (state != ZRT_EP_STATE_IDLE) return;
    if ((events & (uint32_t)(EPOLLIN | EPOLLRDHUP)) != 0u) {
        zrt_http_ep_handle_readable(srv, c);
    }
}

static void zrt_http_ep_accept_all(struct zrt_http_server *srv, size_t idx) {
    zrt_http_reactor *r = &srv->reactors[idx];
    for (;;) {
        int fd;
        int one = 1;
        struct epoll_event ev;
        zrt_http_ep_conn *c;
        fd = accept(srv->listen_fd, NULL, NULL);
        if (fd < 0) {
            if (errno == EINTR) continue;
            break;
        }
        (void)zrt_http_ep_set_blocking(fd, 0);
        zrt_http_set_socket_timeouts(fd);
        (void)setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
        if (zrt_http_stop_requested(srv)) {
            (void)close(fd);
            break;
        }
        if ((size_t)__atomic_load_n(&srv->live_conns, __ATOMIC_RELAXED) >=
            (size_t)(srv->max_conns > 0 ? srv->max_conns : ZRT_HTTP_MAX_CONNS_DEFAULT)) {
            __atomic_fetch_add(&srv->errors, 1u, __ATOMIC_SEQ_CST);
            zrt_http_ep_send_simple(fd, 503);
            (void)close(fd);
            continue;
        }
        c = (zrt_http_ep_conn *)calloc(1u, sizeof *c);
        if (c == NULL) {
            (void)close(fd);
            break;
        }
        c->fd = fd;
        c->reactor = idx;
        __atomic_store_n(&c->state, ZRT_EP_STATE_IDLE, __ATOMIC_SEQ_CST);
        c->deadline_ns = zrt_now_ns() + zrt_http_ep_idle_ns(srv);
        c->phase = ZRT_EP_PHASE_REQ_LINE;
        zrt_http_ep_conn_link(srv, c);
        __atomic_fetch_add(&srv->accepted, 1u, __ATOMIC_RELAXED);
        memset(&ev, 0, sizeof ev);
        ev.events = EPOLLIN | EPOLLONESHOT | EPOLLRDHUP;
        ev.data.ptr = c;
        if (epoll_ctl(r->epoll_fd, EPOLL_CTL_ADD, fd, &ev) != 0) {
            zrt_http_ep_remove(srv, c, 1);
            continue;
        }
    }
}

static void zrt_http_ep_drain_done(struct zrt_http_server *srv, size_t idx) {
    zrt_http_reactor *r = &srv->reactors[idx];
    zrt_http_ep_conn *list;
    pthread_mutex_lock(&srv->ep_mu);
    list = r->done;
    r->done = NULL;
    pthread_mutex_unlock(&srv->ep_mu);
    while (list != NULL) {
        zrt_http_ep_conn *c = list;
        int state;
        list = list->done_next;
        c->done_next = NULL;
        state = __atomic_load_n(&c->state, __ATOMIC_SEQ_CST);
        if (state == ZRT_EP_STATE_DONE_KEEP || state == ZRT_EP_STATE_DONE_CLOSE) {
            if (c->out != NULL && c->out_off < c->out_len) {
                /* M3-3: hand the pending bytes to the reactor via EPOLLOUT so
                 * the worker is not blocked by a slow client. */
                struct epoll_event ev;
                c->write_keep =
                    state == ZRT_EP_STATE_DONE_KEEP && !zrt_http_stop_requested(srv);
                c->deadline_ns = zrt_now_ns() + ZRT_EP_WRITE_DEADLINE_NS;
                __atomic_store_n(&c->state, ZRT_EP_STATE_WAIT_WRITE, __ATOMIC_SEQ_CST);
                memset(&ev, 0, sizeof ev);
                ev.events = EPOLLOUT | EPOLLONESHOT | EPOLLRDHUP;
                ev.data.ptr = c;
                if (epoll_ctl(srv->reactors[c->reactor].epoll_fd, EPOLL_CTL_MOD, c->fd,
                              &ev) != 0) {
                    __atomic_fetch_add(&srv->errors, 1u, __ATOMIC_SEQ_CST);
                    zrt_http_ep_remove(srv, c, 1);
                }
                continue;
            }
            if (state == ZRT_EP_STATE_DONE_KEEP && !zrt_http_stop_requested(srv)) {
                (void)zrt_http_ep_reset_idle(srv, c);
                continue;
            }
            zrt_http_ep_remove(srv, c, 1);
            continue;
        }
        zrt_http_ep_remove(srv, c, state != ZRT_EP_STATE_DETACHED);
    }
}

static void zrt_http_ep_expire(struct zrt_http_server *srv, size_t idx, uint64_t now) {
    zrt_http_ep_conn *c = srv->reactors[idx].conns;
    while (c != NULL) {
        zrt_http_ep_conn *next = c->next;
        int state = __atomic_load_n(&c->state, __ATOMIC_SEQ_CST);
        if (now >= c->deadline_ns) {
            if (state == ZRT_EP_STATE_IDLE) {
                if (c->len > c->scan) {
                    __atomic_fetch_add(&srv->errors, 1u, __ATOMIC_SEQ_CST);
                    zrt_http_ep_send_simple(c->fd, 408);
                }
                zrt_http_ep_remove(srv, c, 1);
            } else if (state == ZRT_EP_STATE_WAIT_WRITE) {
                /* slow client did not drain the pending response in time */
                __atomic_fetch_add(&srv->errors, 1u, __ATOMIC_SEQ_CST);
                zrt_http_ep_remove(srv, c, 1);
            }
        }
        c = next;
    }
}

/* --- workers ------------------------------------------------------------ */

static void zrt_http_ep_process(struct zrt_http_server *srv, zrt_http_ep_req *entry) {
    zrt_http_ep_conn *c = entry->conn;
    zrt_http_request *req = &c->req;
    zrt_http_response res;
    int keep = 0;
    int taken = 0;

    memset(&res, 0, sizeof res);
    res.status = 200;
    res.request = req;
    req->response = &res;
    req->srv = srv;
    req->ep_conn = c;
    req->fd = (int64_t)c->fd;
    req->conn_taken = 0;
    if (srv->handler != NULL) {
        int hr = srv->handler((uint64_t)(uintptr_t)req, (uint64_t)(uintptr_t)&res, srv->user);
        if (hr != 0 && !req->conn_taken) {
            __atomic_fetch_add(&srv->errors, 1u, __ATOMIC_SEQ_CST);
            res.status = 500;
            res.header_count = 0;
            res.hdr_used = 0;
            res.body_len = 0;
        }
    }
    if (req->conn_taken) {
        taken = 1;
    } else if (res.upgrade_ws) {
        /* Upgrade requested but the handler never took the fd: emit the 101
         * through the pending queue, then close (legacy behaviour). */
        char hdr[2048];
        size_t hlen = 0u;
        __atomic_fetch_add(&srv->errors, 1u, __ATOMIC_SEQ_CST);
        if (zrt_http_build_ws_101(req, &res, hdr, sizeof hdr, &hlen)) {
            c->out = (uint8_t *)malloc(hlen == 0u ? 1u : hlen);
            if (c->out != NULL) {
                memcpy(c->out, hdr, hlen);
                c->out_len = hlen;
            }
        }
        keep = 0;
    } else if (!zrt_http_render_response(req, &res, ZRT_HTTP_PENDING_MAX, &c->out, &c->out_len,
                                         &keep)) {
        /* response > 8 MiB pending limit (or internal error): close + count */
        __atomic_fetch_add(&srv->errors, 1u, __ATOMIC_SEQ_CST);
        free(c->out);
        c->out = NULL;
        c->out_len = 0u;
        keep = 0;
    }
    if (keep && zrt_http_stop_requested(srv)) keep = 0;
    free(res.body);

    pthread_mutex_lock(&srv->ep_mu);
    c->serviced += 1u;
    c->out_off = 0u;
    if (taken) {
        __atomic_store_n(&c->state, ZRT_EP_STATE_DETACHED, __ATOMIC_SEQ_CST);
    } else if (keep) {
        __atomic_store_n(&c->state, ZRT_EP_STATE_DONE_KEEP, __ATOMIC_SEQ_CST);
    } else {
        __atomic_store_n(&c->state, ZRT_EP_STATE_DONE_CLOSE, __ATOMIC_SEQ_CST);
    }
    {
        zrt_http_reactor *r = &srv->reactors[c->reactor];
        c->done_next = r->done;
        r->done = c;
    }
    pthread_mutex_unlock(&srv->ep_mu);
    zrt_http_epoll_wake(srv, c->reactor);
    free(entry);
}

static void *zrt_http_ep_worker_main(void *arg) {
    struct zrt_http_server *srv = (struct zrt_http_server *)arg;
    for (;;) {
        zrt_http_ep_req *entry = NULL;
        pthread_mutex_lock(&srv->ep_mu);
        while (srv->ep_queue_len == 0 && !zrt_http_stop_requested(srv)) {
            struct timespec ts;
            if (clock_gettime(CLOCK_REALTIME, &ts) != 0) {
                ts.tv_sec = 0;
                ts.tv_nsec = 0;
            }
            ts.tv_nsec += (long)ZRT_EP_QUEUE_WAIT_MS * 1000000L;
            if (ts.tv_nsec >= 1000000000L) {
                ts.tv_sec += 1;
                ts.tv_nsec -= 1000000000L;
            }
            (void)pthread_cond_timedwait(&srv->ep_cond, &srv->ep_mu, &ts);
        }
        if (srv->ep_queue_len > 0) {
            entry = srv->ep_queue[srv->ep_queue_head];
            srv->ep_queue_head = (srv->ep_queue_head + 1) % srv->ep_queue_cap;
            srv->ep_queue_len -= 1;
        }
        pthread_mutex_unlock(&srv->ep_mu);
        if (entry == NULL) return NULL;
        zrt_http_ep_process(srv, entry);
    }
}

/* --- cleanup + run ------------------------------------------------------ */

static void zrt_http_epoll_server_cleanup(struct zrt_http_server *srv) {
    size_t ri;
    for (ri = 0; ri < ZRT_HTTP_MAX_REACTORS; ri++) {
        zrt_http_reactor *r = &srv->reactors[ri];
        zrt_http_ep_conn *c = r->conns;
        while (c != NULL) {
            zrt_http_ep_conn *next = c->next;
            zrt_http_ep_conn_free(c, 1);
            c = next;
        }
        r->conns = NULL;
        r->conn_count = 0u;
        c = r->done;
        while (c != NULL) {
            zrt_http_ep_conn *next = c->done_next;
            zrt_http_ep_conn_free(c, 1);
            c = next;
        }
        r->done = NULL;
        if (r->epoll_fd >= 0) {
            (void)close(r->epoll_fd);
            r->epoll_fd = -1;
        }
        if (r->wake_fd >= 0) {
            (void)close(r->wake_fd);
            r->wake_fd = -1;
        }
    }
    __atomic_store_n(&srv->live_conns, 0u, __ATOMIC_RELAXED);
    if (srv->ep_queue != NULL) {
        while (srv->ep_queue_len > 0) {
            free(srv->ep_queue[srv->ep_queue_head]);
            srv->ep_queue_head = (srv->ep_queue_head + 1) % srv->ep_queue_cap;
            srv->ep_queue_len -= 1;
        }
    }
    free(srv->ep_queue);
    srv->ep_queue = NULL;
    srv->ep_queue_cap = 0;
    srv->ep_queue_head = 0;
    srv->ep_queue_len = 0;
}

/* M3-5: detach an upgraded WebSocket fd from its reactor's epoll set and
 * restore blocking mode (called from zrt_http_req_take_conn). */
static int zrt_http_ep_detach_conn(struct zrt_http_request *req) {
    if (req == NULL || req->srv == NULL || req->ep_conn == NULL) return 0;
    if (req->ep_conn->reactor < ZRT_HTTP_MAX_REACTORS &&
        req->srv->reactors[req->ep_conn->reactor].epoll_fd >= 0) {
        (void)epoll_ctl(req->srv->reactors[req->ep_conn->reactor].epoll_fd, EPOLL_CTL_DEL,
                        (int)req->fd, NULL);
    }
    (void)zrt_http_ep_set_blocking((int)req->fd, 1);
    return 1;
}

/* M3-5: one reactor event loop. Reactor 0 runs on the zrt_http_server_run()
 * caller thread; reactors 1..N-1 run on their own threads. All reactors share
 * the listener (level-triggered, all may accept: thundering-herd wake-ups are
 * possible but harmless on loopback), the bounded request queue and the worker
 * pool. Each reactor owns its epoll set + connection list. */
static int zrt_http_ep_reactor_loop(struct zrt_http_server *srv, size_t idx) {
    zrt_http_reactor *r = &srv->reactors[idx];
    struct epoll_event events[ZRT_EP_EVENTS];
    int cancel_code = 0;
    size_t i;
    while (!zrt_http_stop_requested(srv)) {
        int n;
        cancel_code = zrt_check_cancelled();
        if (cancel_code != 0) break;
        n = epoll_wait(r->epoll_fd, events, ZRT_EP_EVENTS, ZRT_HTTP_ACCEPT_POLL_MS);
        if (n < 0) {
            if (errno == EINTR) continue;
            break;
        }
        for (i = 0; i < (size_t)n; i++) {
            int fd = events[i].data.fd;
            if (fd == srv->listen_fd) {
                if ((events[i].events & (uint32_t)EPOLLIN) != 0u) {
                    zrt_http_ep_accept_all(srv, idx);
                }
            } else if (fd == r->wake_fd) {
                uint64_t val = 0u;
                (void)read(r->wake_fd, &val, sizeof val);
            } else if (events[i].data.ptr != NULL) {
                zrt_http_ep_handle_event(srv, (zrt_http_ep_conn *)events[i].data.ptr,
                                         events[i].events);
            }
        }
        zrt_http_ep_drain_done(srv, idx);
        zrt_http_ep_expire(srv, idx, zrt_now_ns());
    }
    return cancel_code;
}

static void *zrt_http_ep_reactor_main(void *arg) {
    zrt_http_reactor *r = (zrt_http_reactor *)arg;
    (void)zrt_http_ep_reactor_loop(r->srv, r->index);
    return NULL;
}

static int zrt_http_server_run_epoll(uint64_t handle, zrt_http_handler handler, uint8_t *user) {
    struct zrt_http_server *srv = zrt_http_server_ptr(handle);
    int cancel_code = 0;
    int queue_cap;
    size_t i;
    int setup_ok = 1;
    size_t started_reactors = 0u;

    if (srv == NULL) return (int)ZRT_ERR_HTTP_INVALID;
    (void)pthread_once(&zrt_http_signal_once, zrt_http_install_signals);

    pthread_mutex_lock(&srv->mu);
    if (srv->running) {
        pthread_mutex_unlock(&srv->mu);
        return (int)ZRT_ERR_HTTP_START;
    }
    if (zrt_http_stop_requested(srv)) {
        pthread_mutex_unlock(&srv->mu);
        return (int)ZRT_ERR_HTTP_STOPPED;
    }
    queue_cap = srv->queue_cap * 8;
    if (queue_cap < ZRT_EP_QUEUE_FLOOR) queue_cap = ZRT_EP_QUEUE_FLOOR;
    if (queue_cap > ZRT_EP_QUEUE_MAX) queue_cap = ZRT_EP_QUEUE_MAX;
    srv->ep_queue = (zrt_http_ep_req **)calloc((size_t)queue_cap, sizeof *srv->ep_queue);
    if (srv->ep_queue == NULL) {
        pthread_mutex_unlock(&srv->mu);
        return ZRT_EPOLL_FALLBACK;
    }
    srv->ep_queue_cap = queue_cap;
    srv->ep_queue_len = 0;
    srv->ep_queue_head = 0;
    srv->epoll_mode = 1;
    srv->running = 1;
    srv->handler = handler;
    srv->user = user;
    srv->nthreads = 0u;
    (void)zrt_http_ep_set_blocking(srv->listen_fd, 0);
    for (i = 0; i < srv->nreactors; i++) {
        zrt_http_reactor *r = &srv->reactors[i];
        struct epoll_event ev;
        r->epoll_fd = epoll_create1(EPOLL_CLOEXEC);
        r->wake_fd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
        if (r->epoll_fd < 0 || r->wake_fd < 0) {
            setup_ok = 0;
            break;
        }
        memset(&ev, 0, sizeof ev);
        ev.events = EPOLLIN;
        ev.data.fd = srv->listen_fd;
        if (epoll_ctl(r->epoll_fd, EPOLL_CTL_ADD, srv->listen_fd, &ev) != 0) {
            setup_ok = 0;
            break;
        }
        memset(&ev, 0, sizeof ev);
        ev.events = EPOLLIN;
        ev.data.fd = r->wake_fd;
        if (epoll_ctl(r->epoll_fd, EPOLL_CTL_ADD, r->wake_fd, &ev) != 0) {
            setup_ok = 0;
            break;
        }
    }
    if (!setup_ok) {
        zrt_http_epoll_server_cleanup(srv);
        srv->epoll_mode = 0;
        srv->running = 0;
        pthread_mutex_unlock(&srv->mu);
        return ZRT_EPOLL_FALLBACK;
    }
    for (i = 0; i < srv->workers; i++) {
        if (pthread_create(&srv->threads[i], NULL, zrt_http_ep_worker_main, srv) != 0) break;
        srv->nthreads += 1u;
    }
    if (srv->nthreads == 0u) {
        zrt_http_epoll_server_cleanup(srv);
        srv->epoll_mode = 0;
        srv->running = 0;
        pthread_mutex_unlock(&srv->mu);
        return (int)ZRT_ERR_HTTP_START;
    }
    for (i = 1; i < srv->nreactors; i++) {
        if (pthread_create(&srv->reactors[i].thread, NULL, zrt_http_ep_reactor_main,
                           &srv->reactors[i]) != 0) {
            setup_ok = 0;
            break;
        }
        started_reactors += 1u;
    }
    if (!setup_ok) {
        __atomic_store_n(&srv->stop, 1, __ATOMIC_SEQ_CST);
        pthread_mutex_lock(&srv->ep_mu);
        (void)pthread_cond_broadcast(&srv->ep_cond);
        pthread_mutex_unlock(&srv->ep_mu);
        for (i = 0; i < srv->nreactors; i++) zrt_http_epoll_wake(srv, i);
        for (i = 1; i <= started_reactors; i++) (void)pthread_join(srv->reactors[i].thread, NULL);
        for (i = 0; i < srv->nthreads; i++) (void)pthread_join(srv->threads[i], NULL);
        srv->nthreads = 0u;
        zrt_http_epoll_server_cleanup(srv);
        srv->epoll_mode = 0;
        srv->running = 0;
        pthread_mutex_unlock(&srv->mu);
        return (int)ZRT_ERR_HTTP_START;
    }
    pthread_mutex_unlock(&srv->mu);

    cancel_code = zrt_http_ep_reactor_loop(srv, 0u);

    /* Graceful shutdown: stop accepting, drain in-flight requests, join all
     * reactor threads and workers, then release every connection. */
    __atomic_store_n(&srv->stop, 1, __ATOMIC_SEQ_CST);
    pthread_mutex_lock(&srv->ep_mu);
    (void)pthread_cond_broadcast(&srv->ep_cond);
    pthread_mutex_unlock(&srv->ep_mu);
    for (i = 0; i < srv->nreactors; i++) zrt_http_epoll_wake(srv, i);
    for (i = 1; i < srv->nreactors; i++) {
        (void)pthread_join(srv->reactors[i].thread, NULL);
    }
    for (i = 0; i < srv->nthreads; i++) {
        (void)pthread_join(srv->threads[i], NULL);
    }
    srv->nthreads = 0u;
    for (i = 0; i < srv->nreactors; i++) {
        zrt_http_ep_drain_done(srv, i);
    }
    for (i = 0; i < srv->nreactors; i++) {
        zrt_http_reactor *r = &srv->reactors[i];
        zrt_http_ep_conn *c = r->conns;
        while (c != NULL) {
            zrt_http_ep_conn *next = c->next;
            zrt_http_ep_remove(srv, c, 1);
            c = next;
        }
    }
    zrt_http_epoll_server_cleanup(srv);
    srv->epoll_mode = 0;
    srv->running = 0;
    if (srv->listen_fd >= 0) {
        (void)close(srv->listen_fd);
        srv->listen_fd = -1;
    }
    return cancel_code != 0 ? (int)ZRT_ERR_CANCELLED : 0;
}

#else /* ZRT_HTTP_LEGACY */

static void zrt_http_epoll_server_cleanup(struct zrt_http_server *srv) {
    (void)srv;
}

static void zrt_http_epoll_wake(struct zrt_http_server *srv, size_t reactor) {
    (void)srv;
    (void)reactor;
}

static int zrt_http_ep_detach_conn(struct zrt_http_request *req) {
    if (req != NULL && req->fd >= 0) {
        (void)zrt_http_ep_set_blocking((int)req->fd, 1);
    }
    return 0;
}

static int zrt_http_ep_set_blocking(int fd, int blocking) {
    (void)fd;
    (void)blocking;
    return 0;
}

#endif /* ZRT_HTTP_LEGACY */

int zrt_http_server_run(uint64_t handle, zrt_http_handler handler, uint8_t *user) {
    struct zrt_http_server *srv = zrt_http_server_ptr(handle);
    if (srv == NULL) return (int)ZRT_ERR_HTTP_INVALID;
#if defined(ZRT_HTTP_LEGACY)
    return zrt_http_server_run_legacy(handle, handler, user);
#else
    {
        const char *legacy = getenv("ZRT_HTTP_LEGACY");
        if (legacy != NULL && legacy[0] != '\0') {
            return zrt_http_server_run_legacy(handle, handler, user);
        }
    }
    {
        int rc = zrt_http_server_run_epoll(handle, handler, user);
        if (rc == ZRT_EPOLL_FALLBACK) {
            return zrt_http_server_run_legacy(handle, handler, user);
        }
        return rc;
    }
#endif
}


/* ------------------------------------------------------------------------- */
/* Headless UI runtime (M3-31, docs/ui-runtime-contract.md §1)                */
/* ------------------------------------------------------------------------- */

/* Built-in original 5x7 ASCII bitmap font (95 glyphs for 32..126). Each glyph
 * has 7 rows; a row's low 5 bits are the pixels left->right (bit4 = leftmost).
 * Non-ASCII bytes render as '?'. */
static const uint8_t zrt_ui_font5x7[95][7] = {
    { 0x00u, 0x00u, 0x00u, 0x00u, 0x00u, 0x00u, 0x00u },
    { 0x04u, 0x04u, 0x04u, 0x04u, 0x04u, 0x00u, 0x04u },
    { 0x0Au, 0x0Au, 0x00u, 0x00u, 0x00u, 0x00u, 0x00u },
    { 0x0Au, 0x0Au, 0x1Fu, 0x0Au, 0x1Fu, 0x0Au, 0x0Au },
    { 0x04u, 0x0Fu, 0x14u, 0x0Eu, 0x05u, 0x1Eu, 0x04u },
    { 0x19u, 0x1Au, 0x02u, 0x04u, 0x08u, 0x16u, 0x13u },
    { 0x0Cu, 0x12u, 0x14u, 0x08u, 0x0Au, 0x12u, 0x0Du },
    { 0x04u, 0x04u, 0x00u, 0x00u, 0x00u, 0x00u, 0x00u },
    { 0x02u, 0x04u, 0x08u, 0x08u, 0x08u, 0x04u, 0x02u },
    { 0x08u, 0x04u, 0x02u, 0x02u, 0x02u, 0x04u, 0x08u },
    { 0x00u, 0x04u, 0x15u, 0x0Eu, 0x15u, 0x04u, 0x00u },
    { 0x00u, 0x04u, 0x04u, 0x1Fu, 0x04u, 0x04u, 0x00u },
    { 0x00u, 0x00u, 0x00u, 0x00u, 0x00u, 0x04u, 0x08u },
    { 0x00u, 0x00u, 0x00u, 0x1Fu, 0x00u, 0x00u, 0x00u },
    { 0x00u, 0x00u, 0x00u, 0x00u, 0x00u, 0x00u, 0x04u },
    { 0x01u, 0x01u, 0x02u, 0x04u, 0x08u, 0x10u, 0x10u },
    { 0x0Eu, 0x11u, 0x13u, 0x15u, 0x19u, 0x11u, 0x0Eu },
    { 0x04u, 0x0Cu, 0x04u, 0x04u, 0x04u, 0x04u, 0x0Eu },
    { 0x0Eu, 0x11u, 0x01u, 0x02u, 0x04u, 0x08u, 0x1Fu },
    { 0x1Fu, 0x02u, 0x04u, 0x02u, 0x01u, 0x11u, 0x0Eu },
    { 0x02u, 0x06u, 0x0Au, 0x12u, 0x1Fu, 0x02u, 0x02u },
    { 0x1Fu, 0x10u, 0x1Eu, 0x01u, 0x01u, 0x11u, 0x0Eu },
    { 0x06u, 0x08u, 0x10u, 0x1Eu, 0x11u, 0x11u, 0x0Eu },
    { 0x1Fu, 0x01u, 0x02u, 0x04u, 0x08u, 0x08u, 0x08u },
    { 0x0Eu, 0x11u, 0x11u, 0x0Eu, 0x11u, 0x11u, 0x0Eu },
    { 0x0Eu, 0x11u, 0x11u, 0x0Fu, 0x01u, 0x02u, 0x0Cu },
    { 0x00u, 0x04u, 0x00u, 0x00u, 0x00u, 0x04u, 0x00u },
    { 0x00u, 0x04u, 0x00u, 0x00u, 0x04u, 0x04u, 0x08u },
    { 0x02u, 0x04u, 0x08u, 0x10u, 0x08u, 0x04u, 0x02u },
    { 0x00u, 0x00u, 0x1Fu, 0x00u, 0x1Fu, 0x00u, 0x00u },
    { 0x08u, 0x04u, 0x02u, 0x01u, 0x02u, 0x04u, 0x08u },
    { 0x0Eu, 0x11u, 0x01u, 0x02u, 0x04u, 0x00u, 0x04u },
    { 0x0Eu, 0x11u, 0x17u, 0x15u, 0x17u, 0x10u, 0x0Eu },
    { 0x0Eu, 0x11u, 0x11u, 0x1Fu, 0x11u, 0x11u, 0x11u },
    { 0x1Eu, 0x11u, 0x11u, 0x1Eu, 0x11u, 0x11u, 0x1Eu },
    { 0x0Eu, 0x11u, 0x10u, 0x10u, 0x10u, 0x11u, 0x0Eu },
    { 0x1Cu, 0x12u, 0x11u, 0x11u, 0x11u, 0x12u, 0x1Cu },
    { 0x1Fu, 0x10u, 0x10u, 0x1Eu, 0x10u, 0x10u, 0x1Fu },
    { 0x1Fu, 0x10u, 0x10u, 0x1Eu, 0x10u, 0x10u, 0x10u },
    { 0x0Eu, 0x11u, 0x10u, 0x17u, 0x11u, 0x11u, 0x0Fu },
    { 0x11u, 0x11u, 0x11u, 0x1Fu, 0x11u, 0x11u, 0x11u },
    { 0x0Eu, 0x04u, 0x04u, 0x04u, 0x04u, 0x04u, 0x0Eu },
    { 0x07u, 0x02u, 0x02u, 0x02u, 0x02u, 0x12u, 0x0Cu },
    { 0x11u, 0x12u, 0x14u, 0x18u, 0x14u, 0x12u, 0x11u },
    { 0x10u, 0x10u, 0x10u, 0x10u, 0x10u, 0x10u, 0x1Fu },
    { 0x11u, 0x1Bu, 0x15u, 0x15u, 0x11u, 0x11u, 0x11u },
    { 0x11u, 0x19u, 0x15u, 0x13u, 0x11u, 0x11u, 0x11u },
    { 0x0Eu, 0x11u, 0x11u, 0x11u, 0x11u, 0x11u, 0x0Eu },
    { 0x1Eu, 0x11u, 0x11u, 0x1Eu, 0x10u, 0x10u, 0x10u },
    { 0x0Eu, 0x11u, 0x11u, 0x11u, 0x15u, 0x12u, 0x0Du },
    { 0x1Eu, 0x11u, 0x11u, 0x1Eu, 0x14u, 0x12u, 0x11u },
    { 0x0Fu, 0x10u, 0x10u, 0x0Eu, 0x01u, 0x01u, 0x1Eu },
    { 0x1Fu, 0x04u, 0x04u, 0x04u, 0x04u, 0x04u, 0x04u },
    { 0x11u, 0x11u, 0x11u, 0x11u, 0x11u, 0x11u, 0x0Eu },
    { 0x11u, 0x11u, 0x11u, 0x11u, 0x11u, 0x0Au, 0x04u },
    { 0x11u, 0x11u, 0x11u, 0x15u, 0x15u, 0x1Bu, 0x11u },
    { 0x11u, 0x11u, 0x0Au, 0x04u, 0x0Au, 0x11u, 0x11u },
    { 0x11u, 0x11u, 0x0Au, 0x04u, 0x04u, 0x04u, 0x04u },
    { 0x1Fu, 0x01u, 0x02u, 0x04u, 0x08u, 0x10u, 0x1Fu },
    { 0x0Eu, 0x04u, 0x04u, 0x04u, 0x04u, 0x04u, 0x0Eu },
    { 0x10u, 0x10u, 0x08u, 0x04u, 0x02u, 0x01u, 0x01u },
    { 0x0Eu, 0x04u, 0x04u, 0x04u, 0x04u, 0x04u, 0x0Eu },
    { 0x04u, 0x0Au, 0x11u, 0x00u, 0x00u, 0x00u, 0x00u },
    { 0x00u, 0x00u, 0x00u, 0x00u, 0x00u, 0x00u, 0x1Fu },
    { 0x08u, 0x04u, 0x00u, 0x00u, 0x00u, 0x00u, 0x00u },
    { 0x00u, 0x00u, 0x0Eu, 0x01u, 0x0Fu, 0x11u, 0x0Fu },
    { 0x10u, 0x10u, 0x1Eu, 0x11u, 0x11u, 0x11u, 0x1Eu },
    { 0x00u, 0x00u, 0x0Fu, 0x10u, 0x10u, 0x10u, 0x0Fu },
    { 0x01u, 0x01u, 0x0Fu, 0x11u, 0x11u, 0x11u, 0x0Fu },
    { 0x00u, 0x00u, 0x0Eu, 0x11u, 0x1Fu, 0x10u, 0x0Eu },
    { 0x06u, 0x09u, 0x08u, 0x1Eu, 0x08u, 0x08u, 0x08u },
    { 0x00u, 0x0Fu, 0x11u, 0x11u, 0x0Fu, 0x01u, 0x0Eu },
    { 0x10u, 0x10u, 0x1Eu, 0x11u, 0x11u, 0x11u, 0x11u },
    { 0x04u, 0x00u, 0x0Cu, 0x04u, 0x04u, 0x04u, 0x0Eu },
    { 0x02u, 0x00u, 0x06u, 0x02u, 0x02u, 0x12u, 0x0Cu },
    { 0x10u, 0x10u, 0x12u, 0x14u, 0x18u, 0x14u, 0x12u },
    { 0x0Cu, 0x04u, 0x04u, 0x04u, 0x04u, 0x04u, 0x0Eu },
    { 0x00u, 0x00u, 0x1Au, 0x15u, 0x15u, 0x11u, 0x11u },
    { 0x00u, 0x00u, 0x1Eu, 0x11u, 0x11u, 0x11u, 0x11u },
    { 0x00u, 0x00u, 0x0Eu, 0x11u, 0x11u, 0x11u, 0x0Eu },
    { 0x00u, 0x00u, 0x1Eu, 0x11u, 0x1Eu, 0x10u, 0x10u },
    { 0x00u, 0x00u, 0x0Fu, 0x11u, 0x0Fu, 0x01u, 0x01u },
    { 0x00u, 0x00u, 0x16u, 0x19u, 0x10u, 0x10u, 0x10u },
    { 0x00u, 0x00u, 0x0Fu, 0x10u, 0x0Eu, 0x01u, 0x1Eu },
    { 0x08u, 0x08u, 0x1Eu, 0x08u, 0x08u, 0x09u, 0x06u },
    { 0x00u, 0x00u, 0x11u, 0x11u, 0x11u, 0x13u, 0x0Du },
    { 0x00u, 0x00u, 0x11u, 0x11u, 0x11u, 0x0Au, 0x04u },
    { 0x00u, 0x00u, 0x11u, 0x11u, 0x15u, 0x15u, 0x0Au },
    { 0x00u, 0x00u, 0x11u, 0x0Au, 0x04u, 0x0Au, 0x11u },
    { 0x00u, 0x00u, 0x11u, 0x11u, 0x0Fu, 0x01u, 0x0Eu },
    { 0x00u, 0x00u, 0x1Fu, 0x02u, 0x04u, 0x08u, 0x1Fu },
    { 0x02u, 0x04u, 0x04u, 0x08u, 0x04u, 0x04u, 0x02u },
    { 0x04u, 0x04u, 0x04u, 0x04u, 0x04u, 0x04u, 0x04u },
    { 0x08u, 0x04u, 0x04u, 0x02u, 0x04u, 0x04u, 0x08u },
    { 0x00u, 0x00u, 0x08u, 0x15u, 0x02u, 0x00u, 0x00u },
};


#define ZRT_UI_MAX_HANDLES 64

#define ZRT_UI_BACKEND_HEADLESS 0
#define ZRT_UI_BACKEND_X11 1

typedef struct zrt_ui {
    int32_t w;
    int32_t h;
    uint32_t *fb;      /* w*h pixels, 0xAARRGGBB, row-major */
    uint64_t frame_count; /* atomic */
    int closed;           /* atomic */
    zrt_ui_event queue[ZRT_UI_EVENT_QUEUE];
    int q_head;
    int q_len;
    pthread_mutex_t mu;   /* protects queue */
    int mu_ok;
    /* M3-34: X11 backend state (backend == ZRT_UI_BACKEND_X11 only). */
    int backend;
    int x11_fd; /* -1 when headless/closed */
    uint32_t x11_root;
    uint32_t x11_window;
    uint32_t x11_gc;
    uint32_t x11_visual;
    uint32_t x11_wm_delete;
    uint32_t x11_wm_protocols;
    uint32_t x11_utf8_string;
    int x11_depth;
    int x11_bpp;
    int x11_scanline_pad;
    int x11_byte_order; /* 0 = LSB, 1 = MSB (setup image byte order) */
    uint32_t x11_red_mask;
    uint32_t x11_green_mask;
    uint32_t x11_blue_mask;
    uint8_t *x11_img; /* converted framebuffer for PutImage */
    size_t x11_img_len;
    int x11_max_request_units; /* setup reply maximum_request_length */
} zrt_ui;

static pthread_mutex_t zrt_ui_reg_mu = PTHREAD_MUTEX_INITIALIZER;
static zrt_ui *zrt_ui_slots[ZRT_UI_MAX_HANDLES];
static _Thread_local int32_t zrt_ui_last_error;
static _Thread_local int32_t zrt_ui_last_mode;

static zrt_ui *zrt_ui_lookup(uint64_t handle) {
    size_t idx;
    zrt_ui *ui;
    if (handle == 0u) return NULL;
    idx = (size_t)(handle - 1u);
    if (idx >= ZRT_UI_MAX_HANDLES) return NULL;
    pthread_mutex_lock(&zrt_ui_reg_mu);
    ui = zrt_ui_slots[idx];
    pthread_mutex_unlock(&zrt_ui_reg_mu);
    return ui;
}

static void zrt_ui_push(zrt_ui *ui, int32_t kind, int32_t a, int32_t b, int32_t c,
                        int32_t d) {
    int tail;
    pthread_mutex_lock(&ui->mu);
    if (ui->q_len >= ZRT_UI_EVENT_QUEUE) {
        /* full ring: drop the oldest event (advisory overflow) */
        ui->q_head = (ui->q_head + 1) % ZRT_UI_EVENT_QUEUE;
        ui->q_len -= 1;
        zrt_ui_last_error = ZRT_ERR_UI_EVENT;
    }
    tail = (ui->q_head + ui->q_len) % ZRT_UI_EVENT_QUEUE;
    ui->queue[tail].kind = kind;
    ui->queue[tail].a = a;
    ui->queue[tail].b = b;
    ui->queue[tail].c = c;
    ui->queue[tail].d = d;
    ui->q_len += 1;
    pthread_mutex_unlock(&ui->mu);
}


/* ------------------------------------------------------------------------- */
/* M3-34: minimal X11 protocol client (no libX11, no SHM, local Unix socket)  */
/* ------------------------------------------------------------------------- */
#define ZRT_X11_TIMEOUT_MS 5000
/* Exposure | KeyPress | KeyRelease | ButtonPress | ButtonRelease | StructureNotify */
#define ZRT_X11_EVENT_MASK (0x8000u | 0x1u | 0x2u | 0x4u | 0x8u | 0x20000u)
#define ZRT_X11_ATOM_WM_NAME 39u /* predefined XA_WM_NAME */
#define ZRT_X11_ATOM_ATOM 4u     /* predefined XA_ATOM */

static uint16_t zrt_x11_u16(const uint8_t *p) {
    return (uint16_t)((uint16_t)p[0] | ((uint16_t)p[1] << 8));
}

static uint32_t zrt_x11_u32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) |
           ((uint32_t)p[3] << 24);
}

static void zrt_x11_w16(uint8_t *p, uint16_t v) {
    p[0] = (uint8_t)(v & 0xffu);
    p[1] = (uint8_t)(v >> 8);
}

static void zrt_x11_w32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v & 0xffu);
    p[1] = (uint8_t)((v >> 8) & 0xffu);
    p[2] = (uint8_t)((v >> 16) & 0xffu);
    p[3] = (uint8_t)((v >> 24) & 0xffu);
}

static size_t zrt_x11_pad4(size_t n) {
    return (n + 3u) & ~(size_t)3u;
}

static int zrt_x11_send_all(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t off = 0u;
    while (off < len) {
        ssize_t n = send(fd, p + off, len - off, MSG_NOSIGNAL);
        if (n < 0) {
            if (errno == EINTR) continue;
            return 0;
        }
        if (n == 0) return 0;
        off += (size_t)n;
    }
    return 1;
}

static int zrt_x11_recv_exact(int fd, void *buf, size_t len, int timeout_ms) {
    uint8_t *p = (uint8_t *)buf;
    size_t got = 0u;
    while (got < len) {
        struct pollfd pfd;
        int pr;
        pfd.fd = fd;
        pfd.events = POLLIN;
        pfd.revents = 0;
        pr = poll(&pfd, 1, timeout_ms);
        if (pr <= 0) return 0;
        {
            ssize_t n = recv(fd, p + got, len - got, 0);
            if (n < 0) {
                if (errno == EINTR) continue;
                return 0;
            }
            if (n == 0) return 0;
            got += (size_t)n;
        }
    }
    return 1;
}

/* DISPLAY parsing: only local (:N, unix:N, localhost:N) Unix sockets. */
static int zrt_x11_parse_display(const char *display, char *path, size_t cap) {
    const char *colon;
    const char *num;
    long n = 0;
    if (display == NULL || display[0] == '\0') return 0;
    colon = strrchr(display, ':');
    if (colon == NULL) return 0;
    if (colon != display) {
        size_t hlen = (size_t)(colon - display);
        int ok = (hlen == 4u && memcmp(display, "unix", 4u) == 0) ||
                 (hlen == 9u && memcmp(display, "localhost", 9u) == 0);
        if (!ok) return 0; /* no remote TCP display support */
    }
    num = colon + 1;
    if (*num < '0' || *num > '9') return 0;
    while (*num >= '0' && *num <= '9') {
        n = n * 10 + (long)(*num - '0');
        if (n > 65535) return 0;
        num += 1;
    }
    if (*num != '\0' && *num != '.') return 0; /* ignore screen suffix */
    if (snprintf(path, cap, "/tmp/.X11-unix/X%ld", n) <= 0) return 0;
    return 1;
}

/* Reads ~/.Xauthority (or $XAUTHORITY) and returns the MIT-MAGIC-COOKIE-1
 * data for this host (FamilyLocal), falling back to the first MIT cookie.
 * Missing/invalid auth file is not fatal: the setup is then sent without
 * authentication (documented; a mock or permissive server accepts it). */
static int zrt_x11_read_cookie(char *hostname, size_t hostname_cap, uint8_t *cookie,
                               size_t *cookie_len) {
    const char *path = getenv("XAUTHORITY");
    char pathbuf[1024];
    FILE *f;
    uint8_t *data;
    size_t n;
    size_t off = 0u;
    int found = 0;
    if (path == NULL || path[0] == '\0') {
        const char *home = getenv("HOME");
        if (home == NULL) {
            struct passwd *pw = getpwuid(getuid());
            if (pw != NULL) home = pw->pw_dir;
        }
        if (home == NULL) return 0;
        if (snprintf(pathbuf, sizeof pathbuf, "%s/.Xauthority", home) <= 0) return 0;
        path = pathbuf;
    }
    if (gethostname(hostname, hostname_cap) != 0) return 0;
    hostname[hostname_cap - 1u] = '\0';
    f = fopen(path, "rb");
    if (f == NULL) return 0;
    data = (uint8_t *)malloc(65536u);
    if (data == NULL) {
        (void)fclose(f);
        return 0;
    }
    n = fread(data, 1u, 65536u, f);
    (void)fclose(f);
    while (off + 10u <= n) {
        uint16_t family = zrt_x11_u16(data + off);
        size_t alen = zrt_x11_u16(data + off + 2u);
        size_t nlen = zrt_x11_u16(data + off + 4u);
        size_t namelen = zrt_x11_u16(data + off + 6u);
        size_t dlen = zrt_x11_u16(data + off + 8u);
        size_t need = 10u + zrt_x11_pad4(alen) + zrt_x11_pad4(nlen) +
                      zrt_x11_pad4(namelen) + zrt_x11_pad4(dlen);
        const uint8_t *addr = data + off + 10u;
        const uint8_t *nam = addr + zrt_x11_pad4(alen) + zrt_x11_pad4(nlen);
        const uint8_t *val = nam + zrt_x11_pad4(namelen);
        if (off + need > n) break;
        if (namelen == 18u && memcmp(nam, "MIT-MAGIC-COOKIE-1", 18u) == 0 && dlen > 0u &&
            dlen <= 512u) {
            int local = (family == 0xffffu && alen == strlen(hostname) &&
                         memcmp(addr, hostname, alen) == 0);
            if (local || found == 0) {
                memcpy(cookie, val, dlen);
                *cookie_len = dlen;
                found = local ? 2 : 1;
                if (local) break;
            }
        }
        off += need;
    }
    free(data);
    return found != 0;
}

/* InternAtom: sends the request and waits for the 32-byte reply. */
static uint32_t zrt_x11_intern(int fd, const char *name, size_t len) {
    uint8_t req[128];
    uint8_t rep[32];
    size_t units = 2u + zrt_x11_pad4(len) / 4u;
    if (sizeof req < units * 4u) return 0u;
    memset(req, 0, sizeof req);
    req[0] = 16u; /* InternAtom */
    req[1] = 0u;  /* only-if-exists = false */
    zrt_x11_w16(req + 2, (uint16_t)units);
    zrt_x11_w16(req + 4, (uint16_t)len);
    zrt_x11_w16(req + 6, 0u);
    memcpy(req + 8, name, len);
    if (!zrt_x11_send_all(fd, req, units * 4u)) return 0u;
    if (!zrt_x11_recv_exact(fd, rep, sizeof rep, ZRT_X11_TIMEOUT_MS)) return 0u;
    if (rep[0] != 1u) return 0u;
    return zrt_x11_u32(rep + 8u);
}

static int zrt_x11_change_property(int fd, uint32_t window, uint32_t property, uint32_t type,
                                   uint8_t format, const void *data, size_t nbytes) {
    uint8_t req[1024];
    size_t units = (nbytes + 3u) / 4u;
    size_t total = 24u + units * 4u;
    size_t data_count;
    if (total > sizeof req) return 0;
    data_count = format == 32u ? nbytes / 4u : nbytes;
    memset(req, 0, sizeof req);
    req[0] = 18u; /* ChangeProperty */
    req[1] = 0u;  /* mode = Replace */
    zrt_x11_w16(req + 2, (uint16_t)(6u + units));
    zrt_x11_w32(req + 4, window);
    zrt_x11_w32(req + 8, property);
    zrt_x11_w32(req + 12, type);
    req[16] = format;
    zrt_x11_w32(req + 20, (uint32_t)data_count);
    memcpy(req + 24, data, nbytes);
    return zrt_x11_send_all(fd, req, total);
}

/* Primary setup: connect, auth handshake, pick screen/visual/format, create the
 * window/GC, set WM_NAME/WM_PROTOCOLS, select events and map the window.
 * Returns 1 on success (ui fields populated), 0 on any failure (caller falls
 * back to headless; fd is closed here). */
static int zrt_x11_setup(zrt_ui *ui, const char *display, zstr title) {
    char path[128];
    char hostname[256];
    uint8_t cookie[512];
    size_t cookie_len = 0u;
    uint8_t req[1024];
    uint8_t hdr[8];
    uint8_t *body = NULL;
    size_t body_len;
    size_t vendor_len;
    size_t formats_off;
    size_t screens_off;
    int fd = -1;
    int depth = -1;
    int bpp = 0;
    int scanline_pad = 32;
    int image_order = 0;
    uint32_t visual = 0u;
    uint32_t red_mask = 0u;
    uint32_t green_mask = 0u;
    uint32_t blue_mask = 0u;
    size_t o;
    int i;
    struct sockaddr_un sa;

    if (!zrt_x11_parse_display(display, path, sizeof path)) return 0;
    fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return 0;
    memset(&sa, 0, sizeof sa);
    sa.sun_family = AF_UNIX;
    if (strlen(path) >= sizeof sa.sun_path) {
        (void)close(fd);
        return 0;
    }
    memcpy(sa.sun_path, path, strlen(path) + 1u);
    if (connect(fd, (const struct sockaddr *)&sa, sizeof sa) != 0) {
        (void)close(fd);
        return 0;
    }
    (void)zrt_x11_read_cookie(hostname, sizeof hostname, cookie, &cookie_len);
    if (cookie_len > 900u) cookie_len = 0u; /* setup request buffer safety */
    memset(req, 0, sizeof req);
    req[0] = 'l'; /* little-endian */
    req[1] = 0;
    zrt_x11_w16(req + 2, 11u);
    zrt_x11_w16(req + 4, 0u);
    zrt_x11_w16(req + 6, 18u);
    zrt_x11_w16(req + 8, (uint16_t)cookie_len);
    memcpy(req + 12, "MIT-MAGIC-COOKIE-1", 18u);
    if (cookie_len > 0u) memcpy(req + 12 + zrt_x11_pad4(18u), cookie, cookie_len);
    {
        size_t total = 12u + zrt_x11_pad4(18u) + zrt_x11_pad4(cookie_len);
        if (!zrt_x11_send_all(fd, req, total)) {
            (void)close(fd);
            return 0;
        }
    }
    if (!zrt_x11_recv_exact(fd, hdr, sizeof hdr, ZRT_X11_TIMEOUT_MS)) {
        (void)close(fd);
        return 0;
    }
    if (hdr[0] != 1u) {
        (void)close(fd);
        return 0;
    }
    body_len = zrt_x11_u16(hdr + 6) * 4u;
    if (body_len < 32u) {
        (void)close(fd);
        return 0;
    }
    body = (uint8_t *)malloc(body_len);
    if (body == NULL) {
        (void)close(fd);
        return 0;
    }
    if (!zrt_x11_recv_exact(fd, body, body_len, ZRT_X11_TIMEOUT_MS)) {
        free(body);
        (void)close(fd);
        return 0;
    }
    vendor_len = zrt_x11_u16(body + 16);
    formats_off = 32u + zrt_x11_pad4(vendor_len);
    if (formats_off > body_len) goto fail_body;
    screens_off = formats_off + (size_t)body[21] * 8u;
    if (screens_off > body_len) goto fail_body;
    image_order = (int)body[22];
    /* Pick a TrueColor visual (prefer depth 24, then 32) and its pixmap format. */
    o = screens_off;
    if (o + 40u > body_len || body[20] == 0u) goto fail_body;
    {
        uint8_t root_depth = body[o + 38u];
        uint8_t depth_count = body[o + 39u];
        uint32_t root_visual = zrt_x11_u32(body + o + 32u);
        size_t doff = o + 40u;
        int d;
        (void)root_depth;
        for (d = 0; d < (int)depth_count; d++) {
            uint8_t dpty;
            uint16_t vcount;
            size_t voff;
            int v;
            if (doff + 4u > body_len) goto fail_body;
            dpty = body[doff];
            vcount = zrt_x11_u16(body + doff + 2u);
            voff = doff + 4u;
            for (v = 0; v < (int)vcount; v++) {
                uint32_t vid;
                uint8_t vclass;
                uint32_t rm;
                uint32_t gm;
                uint32_t bm;
                if (voff + 24u > body_len) goto fail_body;
                vid = zrt_x11_u32(body + voff);
                vclass = body[voff + 4u];
                rm = zrt_x11_u32(body + voff + 8u);
                gm = zrt_x11_u32(body + voff + 12u);
                bm = zrt_x11_u32(body + voff + 16u);
                if (vclass == 4u && (depth < 0 || (dpty == 24u && depth != 24) ||
                                     (dpty == 24u && depth == 24) ||
                                     (dpty == 32u && depth != 24))) {
                    depth = (int)dpty;
                    visual = vid;
                    red_mask = rm;
                    green_mask = gm;
                    blue_mask = bm;
                }
                voff += 24u;
            }
            doff = voff;
        }
        if (depth < 0 || visual == 0u) {
            /* fall back to the root visual */
            visual = root_visual;
            depth = 24;
            red_mask = 0x00ff0000u;
            green_mask = 0x0000ff00u;
            blue_mask = 0x000000ffu;
        }
    }
    /* Find the pixmap format for the chosen depth. */
    for (i = 0; i < (int)body[21]; i++) {
        size_t fo = formats_off + (size_t)i * 8u;
        if (fo + 8u > body_len) goto fail_body;
        if ((int)body[fo] == depth && body[fo + 1u] >= 16u) {
            bpp = (int)body[fo + 1u];
            scanline_pad = (int)body[fo + 2u];
        }
    }
    if (bpp == 0 || bpp > 32) bpp = 32;
    ui->x11_fd = fd;
    ui->x11_max_request_units = (int)zrt_x11_u16(body + 18);
    ui->x11_root = zrt_x11_u32(body + o);
    ui->x11_visual = visual;
    ui->x11_depth = depth;
    ui->x11_bpp = bpp;
    ui->x11_scanline_pad = scanline_pad;
    ui->x11_byte_order = image_order;
    ui->x11_red_mask = red_mask;
    ui->x11_green_mask = green_mask;
    ui->x11_blue_mask = blue_mask;
    ui->x11_window = 0x200000u;
    ui->x11_gc = 0x200001u;
    free(body);
    body = NULL;
    ui->x11_wm_delete = zrt_x11_intern(fd, "WM_DELETE_WINDOW", 16u);
    ui->x11_wm_protocols = zrt_x11_intern(fd, "WM_PROTOCOLS", 12u);
    ui->x11_utf8_string = zrt_x11_intern(fd, "UTF8_STRING", 11u);
    if (ui->x11_wm_delete == 0u || ui->x11_wm_protocols == 0u || ui->x11_utf8_string == 0u) {
        (void)close(fd);
        ui->x11_fd = -1;
        return 0;
    }
    /* CreateWindow: depth, wid, parent, x, y, w, h, border, class, visual,
     * CWBackPixel=black. */
    memset(req, 0, sizeof req);
    req[0] = 1u;
    req[1] = (uint8_t)depth;
    zrt_x11_w16(req + 2, 9u);
    zrt_x11_w32(req + 4, ui->x11_window);
    zrt_x11_w32(req + 8, ui->x11_root);
    zrt_x11_w16(req + 12, 0u);
    zrt_x11_w16(req + 14, 0u);
    zrt_x11_w16(req + 16, (uint16_t)ui->w);
    zrt_x11_w16(req + 18, (uint16_t)ui->h);
    zrt_x11_w16(req + 20, 0u);
    zrt_x11_w16(req + 22, 1u); /* InputOutput */
    zrt_x11_w32(req + 24, ui->x11_visual);
    zrt_x11_w32(req + 28, 0x2u); /* CWBackPixel */
    zrt_x11_w32(req + 32, 0u);
    if (!zrt_x11_send_all(fd, req, 36u)) goto fail_fd;
    /* CreateGC (no values). */
    memset(req, 0, sizeof req);
    req[0] = 55u;
    zrt_x11_w16(req + 2, 4u);
    zrt_x11_w32(req + 4, ui->x11_gc);
    zrt_x11_w32(req + 8, ui->x11_window);
    zrt_x11_w32(req + 12, 0u);
    if (!zrt_x11_send_all(fd, req, 16u)) goto fail_fd;
    /* WM_NAME (UTF8_STRING), WM_PROTOCOLS = { WM_DELETE_WINDOW }. */
    if (title.ptr != NULL && title.len > 0u) {
        if (!zrt_x11_change_property(fd, ui->x11_window, ZRT_X11_ATOM_WM_NAME,
                                     ui->x11_utf8_string, 8u, title.ptr, title.len)) {
            goto fail_fd;
        }
    }
    {
        uint8_t atom_data[4];
        zrt_x11_w32(atom_data, ui->x11_wm_delete);
        if (!zrt_x11_change_property(fd, ui->x11_window, ui->x11_wm_protocols,
                                     ZRT_X11_ATOM_ATOM, 32u, atom_data, 4u)) {
            goto fail_fd;
        }
    }
    /* SelectInput via ChangeWindowAttributes(CWEventMask). */
    memset(req, 0, sizeof req);
    req[0] = 2u;
    zrt_x11_w16(req + 2, 4u);
    zrt_x11_w32(req + 4, ui->x11_window);
    zrt_x11_w32(req + 8, 0x800u); /* CWEventMask */
    zrt_x11_w32(req + 12, ZRT_X11_EVENT_MASK);
    if (!zrt_x11_send_all(fd, req, 16u)) goto fail_fd;
    /* MapWindow. */
    memset(req, 0, sizeof req);
    req[0] = 8u;
    zrt_x11_w16(req + 2, 2u);
    zrt_x11_w32(req + 4, ui->x11_window);
    if (!zrt_x11_send_all(fd, req, 8u)) goto fail_fd;
    return 1;

fail_body:
    free(body);
fail_fd:
    if (body != NULL) free(body);
    (void)close(fd);
    ui->x11_fd = -1;
    return 0;
}

static uint32_t zrt_x11_scale_channel(uint8_t v, uint32_t mask) {
    int bits = 0;
    int shift = 0;
    uint32_t m = mask;
    uint32_t out;
    if (m == 0u) return 0u;
    while ((m & 1u) == 0u) {
        shift += 1;
        m >>= 1;
    }
    while ((m & 1u) != 0u) {
        bits += 1;
        m >>= 1;
    }
    if (bits >= 8) {
        out = (uint32_t)v << (bits - 8);
    } else {
        out = (uint32_t)v >> (8 - bits);
    }
    return (out & ((1u << bits) - 1u)) << shift;
}

static uint32_t zrt_x11_convert_pixel(const zrt_ui *ui, uint32_t argb) {
    uint8_t r = (uint8_t)((argb >> 16) & 0xffu);
    uint8_t g = (uint8_t)((argb >> 8) & 0xffu);
    uint8_t b = (uint8_t)(argb & 0xffu);
    return zrt_x11_scale_channel(r, ui->x11_red_mask) |
           zrt_x11_scale_channel(g, ui->x11_green_mask) |
           zrt_x11_scale_channel(b, ui->x11_blue_mask);
}

/* present() on X11: convert the client framebuffer and send PutImage (ZPixmap). */
static int zrt_x11_send_image(zrt_ui *ui) {
    size_t bytes_per_pixel;
    size_t row_bytes;
    size_t data_len;
    size_t x;
    size_t y;
    uint8_t hdr[24];
    if (ui->x11_fd < 0) return 0;
    bytes_per_pixel = (size_t)((ui->x11_bpp + 7) / 8);
    if (bytes_per_pixel < 2u || bytes_per_pixel > 4u) bytes_per_pixel = 4u;
    row_bytes = zrt_x11_pad4((size_t)ui->w * bytes_per_pixel);
    data_len = row_bytes * (size_t)ui->h;
    if (ui->x11_img == NULL || ui->x11_img_len < data_len) {
        free(ui->x11_img);
        ui->x11_img = (uint8_t *)malloc(data_len);
        ui->x11_img_len = data_len;
        if (ui->x11_img == NULL) {
            ui->x11_img_len = 0u;
            return 0;
        }
    }
    memset(ui->x11_img, 0, data_len);
    for (y = 0; y < (size_t)ui->h; y++) {
        for (x = 0; x < (size_t)ui->w; x++) {
            uint32_t value = zrt_x11_convert_pixel(ui, ui->fb[y * (size_t)ui->w + x]);
            uint8_t *px = ui->x11_img + y * row_bytes + x * bytes_per_pixel;
            if (bytes_per_pixel == 4u) {
                if (ui->x11_byte_order == 0) {
                    zrt_x11_w32(px, value);
                } else {
                    px[0] = (uint8_t)(value >> 24);
                    px[1] = (uint8_t)(value >> 16);
                    px[2] = (uint8_t)(value >> 8);
                    px[3] = (uint8_t)value;
                }
            } else if (bytes_per_pixel == 3u) {
                if (ui->x11_byte_order == 0) {
                    px[0] = (uint8_t)value;
                    px[1] = (uint8_t)(value >> 8);
                    px[2] = (uint8_t)(value >> 16);
                } else {
                    px[0] = (uint8_t)(value >> 16);
                    px[1] = (uint8_t)(value >> 8);
                    px[2] = (uint8_t)value;
                }
            } else {
                if (ui->x11_byte_order == 0) {
                    zrt_x11_w16(px, (uint16_t)value);
                } else {
                    px[0] = (uint8_t)(value >> 8);
                    px[1] = (uint8_t)value;
                }
            }
        }
    }
    /* Chunk the image into PutImage requests that fit the server's maximum
     * request length (real servers often cap requests at 256 KiB). */
    {
        size_t max_units = (size_t)ui->x11_max_request_units;
        size_t max_payload;
        size_t rows_per_band;
        size_t y0;
        if (max_units <= 6u) max_units = 65535u;
        max_payload = (max_units - 6u) * 4u;
        if (max_payload < row_bytes) max_payload = row_bytes;
        rows_per_band = max_payload / row_bytes;
        if (rows_per_band < 1u) rows_per_band = 1u;
        for (y0 = 0; y0 < (size_t)ui->h; y0 += rows_per_band) {
            size_t rows = (size_t)ui->h - y0;
            size_t band_len;
            if (rows > rows_per_band) rows = rows_per_band;
            band_len = row_bytes * rows;
            memset(hdr, 0, sizeof hdr);
            hdr[0] = 72u; /* PutImage */
            hdr[1] = 2u;  /* ZPixmap */
            zrt_x11_w16(hdr + 2, (uint16_t)(6u + (band_len + 3u) / 4u));
            zrt_x11_w32(hdr + 4, ui->x11_window);
            zrt_x11_w32(hdr + 8, ui->x11_gc);
            zrt_x11_w16(hdr + 12, (uint16_t)ui->w);
            zrt_x11_w16(hdr + 14, (uint16_t)rows);
            zrt_x11_w16(hdr + 16, 0u);
            zrt_x11_w16(hdr + 18, (uint16_t)y0);
            hdr[20] = 0u; /* left-pad */
            hdr[21] = (uint8_t)ui->x11_depth;
            if (!zrt_x11_send_all(ui->x11_fd, hdr, sizeof hdr)) return 0;
            if (!zrt_x11_send_all(ui->x11_fd, ui->x11_img + y0 * row_bytes, band_len)) {
                return 0;
            }
        }
    }
    return 1;
}

/* Drain pending X11 events into the local ring (non-blocking). */
static void zrt_x11_drain(zrt_ui *ui) {
    if (ui->x11_fd < 0) return;
    for (;;) {
        uint8_t ev[32];
        ssize_t peek;
        peek = recv(ui->x11_fd, ev, sizeof ev, MSG_PEEK | MSG_DONTWAIT);
        if (peek < (ssize_t)sizeof ev) return;
        if (!zrt_x11_recv_exact(ui->x11_fd, ev, sizeof ev, 1000)) return;
        if (ev[0] == 1u) continue; /* stray reply (InternAtom) */
        {
            int type = (int)(ev[0] & 0x7fu);
            if (type == 2) { /* KeyPress: detail = keycode */
                zrt_ui_push(ui, 1, (int32_t)ev[1], 0, 0, 0);
            } else if (type == 4) { /* ButtonPress */
                zrt_ui_push(ui, 2, (int32_t)zrt_x11_u16(ev + 24), (int32_t)zrt_x11_u16(ev + 26),
                            (int32_t)ev[1], (int32_t)zrt_x11_u16(ev + 28));
            } else if (type == 22) { /* ConfigureNotify -> resize */
                zrt_ui_push(ui, 4, (int32_t)zrt_x11_u16(ev + 20),
                            (int32_t)zrt_x11_u16(ev + 22), (int32_t)zrt_x11_u16(ev + 16),
                            (int32_t)zrt_x11_u16(ev + 18));
            } else if (type == 33) { /* ClientMessage */
                if (zrt_x11_u32(ev + 8) == ui->x11_wm_protocols &&
                    zrt_x11_u32(ev + 12) == ui->x11_wm_delete) {
                    __atomic_store_n(&ui->closed, 1, __ATOMIC_RELAXED);
                    zrt_ui_push(ui, 3, 0, 0, 0, 0);
                }
            }
        }
    }
}

static void zrt_x11_destroy(zrt_ui *ui) {
    if (ui->x11_fd >= 0) {
        uint8_t req[8];
        memset(req, 0, sizeof req);
        req[0] = 4u; /* DestroyWindow */
        zrt_x11_w16(req + 2, 2u);
        zrt_x11_w32(req + 4, ui->x11_window);
        (void)zrt_x11_send_all(ui->x11_fd, req, sizeof req);
        (void)close(ui->x11_fd);
        ui->x11_fd = -1;
    }
    free(ui->x11_img);
    ui->x11_img = NULL;
    ui->x11_img_len = 0u;
}

uint64_t zrt_ui_open(int32_t w, int32_t h, zstr title) {
    zrt_ui *ui = NULL;
    uint64_t handle = 0u;
    size_t idx;
    zrt_ui_last_error = 0;
    zrt_ui_last_mode = 0;
    if (w < 1 || h < 1 || w > ZRT_UI_MAX_DIM || h > ZRT_UI_MAX_DIM) {
        zrt_ui_last_error = ZRT_ERR_UI_SIZE;
        return 0u;
    }
    ui = (zrt_ui *)calloc(1u, sizeof *ui);
    if (ui == NULL) {
        zrt_ui_last_error = ZRT_ERR_UI_OPEN;
        return 0u;
    }
    ui->fb = (uint32_t *)calloc((size_t)w * (size_t)h, sizeof(uint32_t));
    if (ui->fb == NULL) {
        free(ui);
        zrt_ui_last_error = ZRT_ERR_UI_OPEN;
        return 0u;
    }
    ui->w = w;
    ui->h = h;
    ui->backend = ZRT_UI_BACKEND_HEADLESS;
    ui->x11_fd = -1;
    if (pthread_mutex_init(&ui->mu, NULL) != 0) {
        free(ui->fb);
        free(ui);
        zrt_ui_last_error = ZRT_ERR_UI_OPEN;
        return 0u;
    }
    ui->mu_ok = 1;
    /* M3-34: real X11 window when DISPLAY is set and ZRT_UI_HEADLESS is not;
     * any connect/auth/setup failure silently falls back to headless (mode 0)
     * with ZRT_ERR_UI_X11 reported through zrt_ui_error(). */
    {
        const char *headless = getenv("ZRT_UI_HEADLESS");
        const char *display = getenv("DISPLAY");
        int want_x11 = (headless == NULL || headless[0] == '\0') && display != NULL &&
                       display[0] != '\0';
        if (want_x11) {
            if (zrt_x11_setup(ui, display, title)) {
                ui->backend = ZRT_UI_BACKEND_X11;
                zrt_ui_last_mode = 1;
            } else {
                zrt_ui_last_error = ZRT_ERR_UI_X11;
                ui->backend = ZRT_UI_BACKEND_HEADLESS;
                ui->x11_fd = -1;
            }
        }
    }
    pthread_mutex_lock(&zrt_ui_reg_mu);
    for (idx = 0u; idx < ZRT_UI_MAX_HANDLES; idx++) {
        if (zrt_ui_slots[idx] == NULL) {
            zrt_ui_slots[idx] = ui;
            handle = (uint64_t)idx + 1u;
            break;
        }
    }
    pthread_mutex_unlock(&zrt_ui_reg_mu);
    if (handle == 0u) {
        zrt_x11_destroy(ui);
        (void)pthread_mutex_destroy(&ui->mu);
        free(ui->fb);
        free(ui);
        zrt_ui_last_error = ZRT_ERR_UI_OPEN;
    }
    return handle;
}

void zrt_ui_close(uint64_t handle) {
    zrt_ui *ui;
    size_t idx;
    if (handle == 0u || handle > (uint64_t)ZRT_UI_MAX_HANDLES) return;
    idx = (size_t)(handle - 1u);
    pthread_mutex_lock(&zrt_ui_reg_mu);
    ui = zrt_ui_slots[idx];
    zrt_ui_slots[idx] = NULL;
    pthread_mutex_unlock(&zrt_ui_reg_mu);
    if (ui == NULL) return;
    if (ui->backend == ZRT_UI_BACKEND_X11) zrt_x11_destroy(ui);
    if (ui->mu_ok) (void)pthread_mutex_destroy(&ui->mu);
    free(ui->fb);
    free(ui);
}

int32_t zrt_ui_width(uint64_t handle) {
    zrt_ui *ui = zrt_ui_lookup(handle);
    return ui == NULL ? 0 : ui->w;
}

int32_t zrt_ui_height(uint64_t handle) {
    zrt_ui *ui = zrt_ui_lookup(handle);
    return ui == NULL ? 0 : ui->h;
}

void zrt_ui_clear(uint64_t handle, uint32_t rgba) {
    zrt_ui *ui = zrt_ui_lookup(handle);
    size_t i;
    size_t n;
    if (ui == NULL) return;
    n = (size_t)ui->w * (size_t)ui->h;
    for (i = 0; i < n; i++) ui->fb[i] = rgba;
}

void zrt_ui_fill_rect(uint64_t handle, int32_t x, int32_t y, int32_t w, int32_t h,
                      uint32_t rgba) {
    zrt_ui *ui = zrt_ui_lookup(handle);
    int64_t x0;
    int64_t y0;
    int64_t x1;
    int64_t y1;
    int64_t yy;
    int64_t xx;
    if (ui == NULL) return;
    if (w <= 0 || h <= 0) return;
    x0 = (int64_t)x;
    y0 = (int64_t)y;
    x1 = x0 + (int64_t)w;
    y1 = y0 + (int64_t)h;
    if (x0 < 0) x0 = 0;
    if (y0 < 0) y0 = 0;
    if (x1 > (int64_t)ui->w) x1 = (int64_t)ui->w;
    if (y1 > (int64_t)ui->h) y1 = (int64_t)ui->h;
    if (x0 >= x1 || y0 >= y1) return;
    for (yy = y0; yy < y1; yy++) {
        uint32_t *row = ui->fb + (size_t)yy * (size_t)ui->w;
        for (xx = x0; xx < x1; xx++) row[xx] = rgba;
    }
}

/* Draw one 5x7 glyph (scale may be > 1); clipped to the framebuffer. */
static void zrt_ui_blit_glyph(zrt_ui *ui, const uint8_t *rows, int64_t px, int64_t py,
                              int32_t scale, uint32_t rgba) {
    int32_t gy;
    int32_t gx;
    for (gy = 0; gy < 7; gy++) {
        uint8_t bits = rows[gy];
        for (gx = 0; gx < 5; gx++) {
            int64_t x;
            int64_t y;
            int32_t sy;
            int32_t sx;
            if ((bits & (uint8_t)(1u << (4 - gx))) == 0u) continue;
            x = px + (int64_t)gx * scale;
            y = py + (int64_t)gy * scale;
            for (sy = 0; sy < scale; sy++) {
                if (y + sy < 0 || y + sy >= ui->h) continue;
                for (sx = 0; sx < scale; sx++) {
                    if (x + sx < 0 || x + sx >= ui->w) continue;
                    ui->fb[(size_t)(y + sy) * (size_t)ui->w + (size_t)(x + sx)] = rgba;
                }
            }
        }
    }
}

void zrt_ui_draw_text(uint64_t handle, int32_t x, int32_t y, zstr s, uint32_t rgba,
                      int32_t scale) {
    zrt_ui *ui = zrt_ui_lookup(handle);
    size_t i;
    if (ui == NULL) return;
    if (scale < 1 || scale > 1024) {
        zrt_ui_last_error = ZRT_ERR_UI_SIZE;
        return;
    }
    if (s.ptr == NULL || s.len == 0u) return;
    for (i = 0; i < s.len; i++) {
        uint8_t ch = s.ptr[i];
        int idx;
        if (ch < 32u || ch > 126u) {
            idx = '?' - 32; /* non-ASCII -> '?' */
        } else {
            idx = (int)ch - 32;
        }
        zrt_ui_blit_glyph(ui, zrt_ui_font5x7[idx], (int64_t)x + (int64_t)i * 6 * scale,
                          (int64_t)y, scale, rgba);
    }
}

uint32_t zrt_ui_pixel(uint64_t handle, int32_t x, int32_t y) {
    zrt_ui *ui = zrt_ui_lookup(handle);
    if (ui == NULL) return 0u;
    if (x < 0 || y < 0 || x >= ui->w || y >= ui->h) return 0u;
    return ui->fb[(size_t)y * (size_t)ui->w + (size_t)x];
}

void zrt_ui_present(uint64_t handle) {
    zrt_ui *ui = zrt_ui_lookup(handle);
    if (ui == NULL) return;
    if (ui->backend == ZRT_UI_BACKEND_X11) {
        if (!zrt_x11_send_image(ui)) zrt_ui_last_error = ZRT_ERR_UI_X11;
    }
    (void)__atomic_add_fetch(&ui->frame_count, 1u, __ATOMIC_RELAXED);
}

int32_t zrt_ui_poll(uint64_t handle, zrt_ui_event *out) {
    zrt_ui *ui = zrt_ui_lookup(handle);
    int closed;
    if (ui == NULL) {
        zrt_ui_last_error = ZRT_ERR_UI_HANDLE;
        return -1;
    }
    if (out == NULL) {
        zrt_ui_last_error = ZRT_ERR_UI_EVENT;
        return -1;
    }
    if (ui->backend == ZRT_UI_BACKEND_X11) zrt_x11_drain(ui);
    pthread_mutex_lock(&ui->mu);
    if (ui->q_len > 0) {
        *out = ui->queue[ui->q_head];
        ui->q_head = (ui->q_head + 1) % ZRT_UI_EVENT_QUEUE;
        ui->q_len -= 1;
        pthread_mutex_unlock(&ui->mu);
        return 1;
    }
    closed = __atomic_load_n(&ui->closed, __ATOMIC_RELAXED);
    pthread_mutex_unlock(&ui->mu);
    return closed ? -1 : 0;
}

int32_t zrt_ui_poll_raw(uint64_t handle, uint8_t *out) {
    zrt_ui_event ev;
    int32_t rc;
    if (out == NULL) {
        zrt_ui_last_error = ZRT_ERR_UI_EVENT;
        return -1;
    }
    rc = zrt_ui_poll(handle, &ev);
    if (rc == 1) {
        memcpy(out, &ev, sizeof ev);
    }
    return rc;
}

void zrt_ui_inject_key(uint64_t handle, int32_t key) {
    zrt_ui *ui = zrt_ui_lookup(handle);
    if (ui == NULL) return;
    zrt_ui_push(ui, 1, key, 0, 0, 0);
}

void zrt_ui_inject_mouse(uint64_t handle, int32_t x, int32_t y, int32_t buttons) {
    zrt_ui *ui = zrt_ui_lookup(handle);
    if (ui == NULL) return;
    zrt_ui_push(ui, 2, x, y, buttons, 0);
}

void zrt_ui_inject_close(uint64_t handle) {
    zrt_ui *ui = zrt_ui_lookup(handle);
    if (ui == NULL) return;
    __atomic_store_n(&ui->closed, 1, __ATOMIC_RELAXED);
    zrt_ui_push(ui, 3, 0, 0, 0, 0);
}

uint64_t zrt_ui_frame_count(uint64_t handle) {
    zrt_ui *ui = zrt_ui_lookup(handle);
    if (ui == NULL) return 0u;
    return __atomic_load_n(&ui->frame_count, __ATOMIC_RELAXED);
}

int32_t zrt_ui_error(void) {
    return zrt_ui_last_error;
}

int32_t zrt_ui_mode(void) {
    return zrt_ui_last_mode;
}
