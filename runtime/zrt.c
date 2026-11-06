/* zrt.c — Z language M1 C runtime implementation.
 *
 * OWNER: backend teammate. Build:  zig cc -std=c11 -O2 -Wall -Wextra -Werror
 * Design rules (docs/m1-language.md §13):
 *   - panic path: no heap allocation, no printf formatting, static messages.
 *   - safety checks are never compiled out (§8.4), so checked arithmetic lives
 *     in this runtime and is always active.
 *   - text search has a real SIMD path (SSE2 baseline / AVX2 when the
 *     translation unit is built for it) plus a scalar reference used for
 *     differential tests and benchmarking.
 */
#include "zrt.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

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
    if (code == 0u) return "ok";
    for (i = 0; i < g_error_count; i++) {
        if (g_errors[i].code == code) return g_errors[i].name;
    }
    return "unknown error";
}

uint32_t zrt_error_code(const char *name) {
    size_t i;
    if (name == NULL) return 0u;
    if (strcmp(name, "OutOfMemory") == 0) return ZRT_ERR_OUT_OF_MEMORY;
    for (i = 0; i < g_error_count; i++) {
        if (strcmp(g_errors[i].name, name) == 0) return g_errors[i].code;
    }
    return 0u;
}
