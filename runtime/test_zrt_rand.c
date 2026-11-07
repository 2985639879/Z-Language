/* test_zrt_rand.c — M3-1 cryptographic random bytes (zrt_random_bytes) test.
 *
 * Hermetic: exercises the OS CSPRNG path (getrandom(2) via <sys/random.h>),
 * length handling, statistical non-degeneracy, independence of draws and the
 * documented error/invalid-argument behaviour. The /dev/urandom fallback is
 * unreachable on normal hosts (getrandom is available), so it is covered by
 * code review, not by this test.
 *
 * Build & run:
 *   zig cc -std=c11 -O2 -Wall -Wextra -Werror -pthread runtime/zrt.c \
 *       runtime/test_zrt_rand.c -I runtime -o /tmp/zrt_rand_test && /tmp/zrt_rand_test
 */
#define _POSIX_C_SOURCE 200809L

#include "zrt.h"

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

static int all_bytes_are(const uint8_t *buf, size_t len, uint8_t value) {
    size_t i;
    for (i = 0; i < len; i++) {
        if (buf[i] != value) return 0;
    }
    return 1;
}

static void test_error_names(void) {
    check(strcmp(zrt_error_name((uint32_t)ZRT_ERR_RAND_IO), "RandIo") == 0,
          "rand: error name RandIo");
    check(strcmp(zrt_error_name((uint32_t)ZRT_ERR_RAND_INVALID), "RandInvalid") == 0,
          "rand: error name RandInvalid");
}

static void test_fill_lengths(void) {
    static const size_t lens[] = {1u, 16u, 32u, 1024u};
    size_t li;
    for (li = 0; li < sizeof lens / sizeof lens[0]; li++) {
        size_t len = lens[li];
        uint8_t *buf = (uint8_t *)malloc(len);
        int32_t rc;
        check(buf != NULL, "rand: buffer allocated");
        if (buf == NULL) return;
        memset(buf, 0xAA, len);
        rc = zrt_random_bytes(buf, len);
        check(rc == 0, "rand: fill returns 0");
        if (len > 1u) {
            check(!all_bytes_are(buf, len, 0xAAu),
                  "rand: fill replaced the buffer contents (len > 1)");
        }
        if (len == 1024u) {
            size_t i;
            size_t distinct = 0u;
            int seen[256];
            memset(seen, 0, sizeof seen);
            for (i = 0; i < len; i++) seen[buf[i]] = 1;
            for (i = 0; i < 256u; i++) distinct += (size_t)(seen[i] != 0);
            check(distinct > 200u, "rand: 1024-byte sample has > 200 distinct values");
            check(!all_bytes_are(buf, len, 0u), "rand: 1024-byte sample is not all zero");
        }
        free(buf);
    }
}

static void test_draws_differ(void) {
    static const size_t lens[] = {16u, 32u, 1024u};
    size_t li;
    for (li = 0; li < sizeof lens / sizeof lens[0]; li++) {
        size_t len = lens[li];
        uint8_t *a = (uint8_t *)malloc(len);
        uint8_t *b = (uint8_t *)malloc(len);
        check(a != NULL && b != NULL, "rand: draw buffers allocated");
        if (a == NULL || b == NULL) {
            free(a);
            free(b);
            return;
        }
        check(zrt_random_bytes(a, len) == 0, "rand: draw A returns 0");
        check(zrt_random_bytes(b, len) == 0, "rand: draw B returns 0");
        check(memcmp(a, b, len) != 0, "rand: two independent draws differ");
        free(a);
        free(b);
    }
}

static void test_single_byte(void) {
    enum { N = 64 };
    uint8_t samples[N];
    int seen[256];
    size_t i;
    size_t distinct = 0u;
    int all_same = 1;
    memset(seen, 0, sizeof seen);
    for (i = 0; i < (size_t)N; i++) {
        samples[i] = 0u;
        check(zrt_random_bytes(&samples[i], 1u) == 0, "rand: 1-byte draw returns 0");
        seen[samples[i]] = 1;
    }
    for (i = 0; i < 256u; i++) distinct += (size_t)(seen[i] != 0);
    for (i = 1; i < (size_t)N; i++) {
        if (samples[i] != samples[0]) all_same = 0;
    }
    check(!all_same, "rand: 64 one-byte draws are not all identical");
    check(distinct >= 8u, "rand: 64 one-byte draws show reasonable spread");
}

static void test_invalid_arguments(void) {
    uint8_t buf[4] = {0u, 0u, 0u, 0u};
    check(zrt_random_bytes(NULL, 1u) == ZRT_ERR_RAND_INVALID,
          "rand: NULL buffer with len > 0 -> RandInvalid");
    check(zrt_random_bytes(NULL, 0u) == 0,
          "rand: NULL buffer with len 0 is a successful no-op");
    check(zrt_random_bytes(buf, 0u) == 0,
          "rand: len 0 with a valid buffer is a successful no-op");
    check(zrt_random_bytes(NULL, (size_t)-1) == ZRT_ERR_RAND_INVALID,
          "rand: NULL buffer with huge len -> RandInvalid");
}

int main(void) {
    test_error_names();
    test_fill_lengths();
    test_draws_differ();
    test_single_byte();
    test_invalid_arguments();
    printf("zrt rand tests: %d checks, %d failures\n", g_checks, g_failures);
    return g_failures == 0 ? 0 : 1;
}
