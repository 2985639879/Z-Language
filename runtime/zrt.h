/* zrt.h — Z language M1 C runtime.
 *
 * OWNER: backend teammate. Generated C code includes this header; `zig cc`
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
