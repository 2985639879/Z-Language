/* test_zrt.c — standalone differential/unit test for the Z C runtime.
 *
 * Build & run:
 *   zig cc -std=c11 -O2 -Wall -Wextra -Werror runtime/zrt.c runtime/test_zrt.c \
 *       -I runtime -o /tmp/zrt_test && /tmp/zrt_test
 *
 * Exit code 0 = all checks pass. This is the evidence that the SIMD text
 * search, UTF-8 helpers, string helpers, arena and error registry behave
 * correctly independent of the Zig compiler front end.
 */
#include "zrt.h"

#include <stdio.h>
#include <string.h>

static int g_failures;
static int g_checks;

static void check(int ok, const char *what, size_t i) {
    g_checks++;
    if (!ok) {
        g_failures++;
        printf("FAIL: %s (case %zu)\n", what, i);
    }
}

static zstr S(const char *s) {
    zstr r;
    r.ptr = (const uint8_t *)s;
    r.len = strlen(s);
    return r;
}

static void test_find_case(const uint8_t *hay, size_t hlen,
                           const uint8_t *needle, size_t nlen, size_t start,
                           size_t expected, size_t case_id) {
    size_t a = zrt_str_find_at(hay, hlen, needle, nlen, start);
    size_t b = zrt_str_find_naive_at(hay, hlen, needle, nlen, start);
    check(a == b, "simd == naive", case_id);
    check(a == expected, "expected position", case_id);
}

static uint32_t rng_state = 0x12345678u;
static uint32_t rng(void) {
    rng_state ^= rng_state << 13;
    rng_state ^= rng_state >> 17;
    rng_state ^= rng_state << 5;
    return rng_state;
}

static void test_find_fixed(void) {
    test_find_case((const uint8_t *)"hello world", 11, (const uint8_t *)"wor", 3, 0, 6, 0);
    test_find_case((const uint8_t *)"hello world", 11, (const uint8_t *)"hello", 5, 0, 0, 1);
    test_find_case((const uint8_t *)"hello world", 11, (const uint8_t *)"world", 5, 0, 6, 2);
    test_find_case((const uint8_t *)"hello world", 11, (const uint8_t *)"world", 5, 1, 6, 3);
    test_find_case((const uint8_t *)"hello world", 11, (const uint8_t *)"world", 5, 7, (size_t)-1, 4);
    test_find_case((const uint8_t *)"hello world", 11, (const uint8_t *)"o", 1, 0, 4, 5);
    test_find_case((const uint8_t *)"hello world", 11, (const uint8_t *)"o", 1, 5, 7, 6);
    test_find_case((const uint8_t *)"hello world", 11, (const uint8_t *)"", 0, 3, 3, 7);
    test_find_case((const uint8_t *)"", 0, (const uint8_t *)"a", 1, 0, (size_t)-1, 8);
    test_find_case((const uint8_t *)"a", 1, (const uint8_t *)"a", 1, 0, 0, 9);
    test_find_case((const uint8_t *)"a", 1, (const uint8_t *)"a", 1, 1, (size_t)-1, 10);
    /* needle longer than the remaining haystack */
    test_find_case((const uint8_t *)"ab", 2, (const uint8_t *)"abc", 3, 0, (size_t)-1, 11);
    /* boundary: match starts exactly at hlen-nlen */
    test_find_case((const uint8_t *)"xxabcd", 6, (const uint8_t *)"abcd", 4, 0, 2, 12);
}

/* Deterministic differential fuzz: SIMD engine must agree with the naive one
 * on every (haystack, needle, start) combination. */
static void test_find_fuzz(void) {
    uint8_t hay[300];
    uint8_t needle[70];
    size_t iter;
    for (iter = 0; iter < 400; iter++) {
        size_t hlen = (size_t)(rng() % sizeof(hay));
        size_t nlen = 1u + (size_t)(rng() % sizeof(needle));
        size_t i;
        size_t start;
        if (nlen > hlen) nlen = hlen == 0 ? 1 : hlen;
        for (i = 0; i < hlen; i++) hay[i] = (uint8_t)('a' + (rng() % 4));
        for (i = 0; i < nlen; i++) needle[i] = (uint8_t)('a' + (rng() % 4));
        /* plant the needle at a random position in half of the cases */
        if (nlen <= hlen && (rng() & 1u)) {
            size_t pos = (size_t)(rng() % (hlen - nlen + 1));
            memcpy(hay + pos, needle, nlen);
        }
        start = (size_t)(rng() % (hlen + 1));
        {
            size_t a = zrt_str_find_at(hay, hlen, needle, nlen, start);
            size_t b = zrt_str_find_naive_at(hay, hlen, needle, nlen, start);
            check(a == b, "fuzz simd == naive", iter);
            if (a != (size_t)-1) {
                size_t p = (size_t)(rng() % 2) ? 0 : a;
                (void)p;
                check(memcmp(hay + a, needle, nlen) == 0, "fuzz match bytes", iter);
            }
        }
    }
}

static void test_canonical_abi(void) {
    zstr hay = S("the quick brown fox jumps over the lazy dog");
    check(zrt_str_find_simd(hay, S("quick")) == 4, "canonical simd", 0);
    check(zrt_str_find_naive(hay, S("quick")) == 4, "canonical naive", 1);
    check(zrt_str_find_simd(hay, S("cat")) == -1, "canonical miss", 2);
    check(zrt_str_find_simd(hay, S("")) == 0, "canonical empty", 3);
    check(zrt_str_find_simd(hay, S("dog")) == 40, "canonical tail", 4);
}

static void test_strings(void) {
    check(zrt_str_eq(S("abc"), S("abc")), "eq", 0);
    check(!zrt_str_eq(S("abc"), S("abd")), "ne", 1);
    check(zrt_str_cmp(S("abc"), S("abd")) < 0, "cmp lt", 2);
    check(zrt_str_cmp(S("abc"), S("abc")) == 0, "cmp eq", 3);
    check(zrt_str_cmp(S("abd"), S("abc")) > 0, "cmp gt", 4);
    check(zrt_str_starts_with(S("hello"), S("he")), "starts", 5);
    check(!zrt_str_starts_with(S("he"), S("hello")), "starts short", 6);
    check(zrt_str_ends_with(S("hello"), S("lo")), "ends", 7);
    check(zrt_str_contains(S("hello"), S("ell")), "contains", 8);
    check(!zrt_str_contains(S("hello"), S("xyz")), "contains miss", 9);
    {
        zstr sub = zrt_str_sub(S("hello"), 1, 4);
        check(sub.len == 3 && memcmp(sub.ptr, "ell", 3) == 0, "sub", 10);
    }
    check(zrt_str_at(S("abc"), 1) == 'b', "at", 11);
}

static void test_utf8(void) {
    uint32_t cp = 0;
    check(zrt_utf8_decode((const uint8_t *)"A", 1, &cp) == 1 && cp == 'A', "utf8 ascii", 0);
    check(zrt_utf8_decode((const uint8_t *)"\xC3\xA9", 2, &cp) == 2 && cp == 0xE9, "utf8 e9", 1);
    check(zrt_utf8_decode((const uint8_t *)"\xE4\xB8\xAD", 3, &cp) == 3 && cp == 0x4E2D, "utf8 cjk", 2);
    check(zrt_utf8_decode((const uint8_t *)"\xF0\x9F\x98\x80", 4, &cp) == 4 && cp == 0x1F600, "utf8 emoji", 3);
    check(zrt_utf8_decode((const uint8_t *)"\xFF", 1, &cp) == 0, "utf8 invalid", 4);
    check(zrt_utf8_decode((const uint8_t *)"\xE4\xB8", 2, &cp) == 0, "utf8 truncated", 5);
    {
        uint8_t buf[4];
        size_t n = zrt_utf8_encode(0x4E2D, buf, sizeof(buf));
        check(n == 3 && memcmp(buf, "\xE4\xB8\xAD", 3) == 0, "utf8 encode", 6);
        check(zrt_utf8_encode(0x110000, buf, sizeof(buf)) == 0, "utf8 encode invalid", 7);
    }
}

static void test_arena(void) {
    zrt_arena a;
    void *p1;
    void *p2;
    zrt_arena_init(&a, 64);
    p1 = zrt_arena_alloc(&a, 10);
    p2 = zrt_arena_alloc(&a, 1000);
    check(p1 != NULL && p2 != NULL, "arena alloc", 0);
    check(((uintptr_t)p1 % 16u) == 0 && ((uintptr_t)p2 % 16u) == 0, "arena align", 1);
    zrt_arena_reset(&a);
    check(a.head == NULL, "arena reset", 2);
    zrt_arena_deinit(&a);
}

static void test_errors(void) {
    static const zrt_error_entry entries[] = {{7u, "divide_by_zero"}, {9u, "not_found"}};
    zrt_register_errors(entries, sizeof(entries) / sizeof(entries[0]));
    check(strcmp(zrt_error_name(7u), "divide_by_zero") == 0, "err name", 0);
    check(strcmp(zrt_error_name(9u), "not_found") == 0, "err name 2", 1);
    check(zrt_error_code("not_found") == 9u, "err code", 2);
    check(zrt_error_code("nope") == 0u, "err code miss", 3);
    check(strcmp(zrt_error_name(ZRT_ERR_OUT_OF_MEMORY), "OutOfMemory") == 0, "err oom", 4);
}

static void test_alloc(void) {
    void *p = zrt_alloc(100);
    check(p != NULL, "alloc", 0);
    check(((uintptr_t)p % 16u) == 0, "alloc align", 1);
    zrt_free(p, 100);
    check(zrt_alloc(0) != NULL, "alloc zero non-null", 2);
}

int main(void) {
    test_find_fixed();
    test_find_fuzz();
    test_canonical_abi();
    test_strings();
    test_utf8();
    test_arena();
    test_errors();
    test_alloc();
    printf("zrt tests: %d checks, %d failures\n", g_checks, g_failures);
    return g_failures == 0 ? 0 : 1;
}
