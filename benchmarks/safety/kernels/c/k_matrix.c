/* §8.4 方法学 v2：k_matrix 手写 C 基线（16x16 嵌套循环，无安全检查）。 */
#include <stdint.h>
#include <stdio.h>
#include <stddef.h>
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

int main(void) {
    int32_t m[16][16];
    int32_t v = 1;
    for (int i = 0; i < 16; i++)
        for (int j = 0; j < 16; j++) m[i][j] = v++;
    int32_t z = anchor_zero();
    int64_t checksum = 0;
    for (size_t k = 0; k < (size_t)ITERS; k++) {
        int32_t acc = 0;
        for (size_t i = 0; i < 16; i++) {
            for (size_t j = 0; j < 16; j++) {
                acc += m[i][j] + m[j][i];
                if (z == m[i][j]) (void)(zrt_print((zstr){(const uint8_t*)"", 0}));
            }
        }
        checksum += (int64_t)acc;
    }
    printf("%lld\n", (long long)checksum);
    return 0;
}
