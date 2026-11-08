/* test_zrt_alloc.c — M3-4 §9.4 allocation accounting self-test.
 *
 * Verifies zrt_alloc_count()/zrt_alloc_bytes()/zrt_alloc_reset() semantics:
 * successful allocations only, 16-byte rounding, realloc counting, reset,
 * no subtraction on free, and atomic aggregation from multiple threads.
 *
 * NOTE: this test drives the runtime API directly. The Z `@alloc` path is the
 * same zrt_alloc call (codegen emits it); it is exercised end-to-end by
 * benchmarks/alloc/prog.z and the stdlib tests.
 *
 * Build & run:
 *   zig cc -std=c11 -O2 -Wall -Wextra -Werror -pthread runtime/zrt.c \
 *       runtime/test_zrt_alloc.c -I runtime -o /tmp/zrt_alloc_test && /tmp/zrt_alloc_test
 */
#define _POSIX_C_SOURCE 200809L

#include "zrt.h"

#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int g_checks;
static int g_failures;

static void check(int ok, const char *what) {
    g_checks += 1;
    if (!ok) {
        g_failures += 1;
        printf("FAIL: %s\n", what);
    }
}

static uint64_t round16(size_t n) {
    size_t size = (n + 15u) & ~(size_t)15u;
    if (size == 0u) size = 16u;
    return (uint64_t)size;
}

static void test_basic_counts(void) {
    void *a;
    void *b;
    void *c;
    uint64_t count;
    uint64_t bytes;

    zrt_alloc_reset();
    check(zrt_alloc_count() == 0u && zrt_alloc_bytes() == 0u,
          "alloc: reset starts at zero");
    a = zrt_alloc(1u);
    b = zrt_alloc(16u);
    c = zrt_alloc(100u);
    check(a != NULL && b != NULL && c != NULL, "alloc: three blocks allocated");
    count = zrt_alloc_count();
    bytes = zrt_alloc_bytes();
    check(count == 3u, "alloc: count == 3 after three allocations");
    check(bytes == round16(1u) + round16(16u) + round16(100u),
          "alloc: bytes use 16-byte rounded sizes");
    check(bytes == 16u + 16u + 112u, "alloc: rounded byte total is 144");
    zrt_free(a, 1u);
    zrt_free(b, 16u);
    zrt_free(c, 100u);
    check(zrt_alloc_count() == count && zrt_alloc_bytes() == bytes,
          "alloc: free does not subtract (allocation volume semantics)");
}

static void test_realloc(void) {
    void *p;
    uint64_t count;
    uint64_t bytes;

    zrt_alloc_reset();
    p = zrt_realloc(NULL, 0u, 32u);
    check(p != NULL, "realloc: grow from NULL");
    check(zrt_alloc_count() == 1u && zrt_alloc_bytes() == 32u,
          "realloc: NULL -> 32 counts one 32-byte allocation");
    count = zrt_alloc_count();
    bytes = zrt_alloc_bytes();
    p = zrt_realloc(p, 32u, 64u);
    check(p != NULL, "realloc: grow 32 -> 64");
    check(zrt_alloc_count() == count + 1u,
          "realloc: realloc counts as one new allocation");
    check(zrt_alloc_bytes() == bytes + 64u,
          "realloc: bytes add the new (rounded) size");
    zrt_free(p, 64u);
}

static void test_reset(void) {
    void *p;
    zrt_alloc_reset();
    p = zrt_alloc(64u);
    check(p != NULL, "reset: allocation before reset");
    check(zrt_alloc_count() == 1u, "reset: count before reset");
    zrt_alloc_reset();
    check(zrt_alloc_count() == 0u && zrt_alloc_bytes() == 0u,
          "reset: counters cleared");
    zrt_free(p, 64u);
    check(zrt_alloc_count() == 0u && zrt_alloc_bytes() == 0u,
          "reset: free after reset stays zero");
}

/* 4 threads x 100 allocations => atomic counters must aggregate exactly. */
static void *alloc_thread(void *arg) {
    int i;
    (void)arg;
    for (i = 0; i < 100; i++) {
        void *p = zrt_alloc(16u);
        if (p != NULL) zrt_free(p, 16u);
    }
    return NULL;
}

static void test_threaded(void) {
    pthread_t t[4];
    int i;
    int ok = 1;

    zrt_alloc_reset();
    for (i = 0; i < 4; i++) {
        if (pthread_create(&t[i], NULL, alloc_thread, NULL) != 0) ok = 0;
    }
    for (i = 0; i < 4; i++) pthread_join(t[i], NULL);
    check(ok, "alloc: threads created");
    check(zrt_alloc_count() == 400u, "alloc: 4 threads x 100 allocations counted");
    check(zrt_alloc_bytes() == 400u * 16u, "alloc: threaded byte total");
}

int main(void) {
    test_basic_counts();
    test_realloc();
    test_reset();
    test_threaded();
    printf("zrt alloc tests: %d checks, %d failures\n", g_checks, g_failures);
    return g_failures == 0 ? 0 : 1;
}
