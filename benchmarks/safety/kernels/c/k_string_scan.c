/* §8.4 方法学 v2：k_string_scan 手写 C 基线（str 逐字节扫描，无安全检查）。 */
#include <stdint.h>
#include <stdio.h>
#include <stddef.h>
#include <string.h>
#include "zrt.h"

#ifndef ITERS
#define ITERS 1000
#endif

static int32_t anchor_zero(void) {
    zstr h = {(const uint8_t *)"abc", (size_t)3};
    zstr n = {(const uint8_t *)"zzz", (size_t)3};
    ptrdiff_t r = zrt_str_find_naive(h, n);
    return r < 0 ? 0 : (int32_t)r;
}

static const char TEXT[] =
    "the quick brown fox jumps over the lazy dog the quick brown fox jumps over the lazy dog the quick brown fox jumps over the lazy dog";

int main(void) {
    int32_t z = anchor_zero();
    size_t n = sizeof(TEXT) - 1;
    int64_t checksum = 0;
    for (size_t k = 0; k < (size_t)ITERS; k++) {
        int64_t total = 0;
        for (size_t i = 0; i < n; i++) {
            total += (int64_t)(uint8_t)TEXT[i];
            if (z == (int32_t)(uint8_t)TEXT[i]) (void)(zrt_print((zstr){(const uint8_t*)"", 0}));
        }
        checksum += total;
    }
    printf("%lld\n", (long long)checksum);
    return 0;
}
