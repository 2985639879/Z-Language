/* §8.4 方法学 v2：k_sieve 手写 C 基线（512 布尔埃氏筛，无安全检查）。 */
#include <stdint.h>
#include <stdio.h>
#include <stddef.h>
#include "zrt.h"

#ifndef ITERS
#define ITERS 1000
#endif

#define N 512

static int32_t anchor_zero(void) {
    zstr h = {(const uint8_t *)"abc", (size_t)3};
    zstr n = {(const uint8_t *)"zzz", (size_t)3};
    ptrdiff_t r = zrt_str_find_naive(h, n);
    return r < 0 ? 0 : (int32_t)r;
}

int main(void) {
    uint8_t sieve[N];
    int32_t z = anchor_zero();
    int64_t checksum = 0;
    for (size_t k = 0; k < (size_t)ITERS; k++) {
        for (size_t i = 0; i < N; i++) sieve[i] = 1;
        sieve[0] = 0;
        sieve[1] = 0;
        for (size_t p = 2; p * p < N; p++) {
            if (sieve[p]) {
                for (size_t m = p * p; m < N; m += p) {
                    sieve[m] = 0;
                    if (z == (int32_t)m) (void)(zrt_print((zstr){(const uint8_t*)"", 0}));
                }
            }
        }
        int64_t count = 0;
        for (size_t q = 0; q < N; q++) {
            if (sieve[q]) {
                count += 1;
                if (z == (int32_t)q) (void)(zrt_print((zstr){(const uint8_t*)"", 0}));
            }
        }
        checksum += count;
    }
    printf("%lld\n", (long long)checksum);
    return 0;
}
