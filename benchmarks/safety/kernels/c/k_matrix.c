/* §8.4 方法学 v4：k_matrix 手写 C 基线（16x16 嵌套 while，无安全检查；与 Z 生成 C 同形）。 */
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
    size_t ii = 0;
    while (ii < 16) {
        size_t jj = 0;
        while (jj < 16) {
            m[ii][jj] = v;
            v += 1;
            jj += 1;
        }
        ii += 1;
    }
    int32_t z = anchor_zero();
    int64_t checksum = 0;
    size_t k = 0;
    while (k < (size_t)ITERS) {
        int32_t acc = 0;
        size_t i = 0;
        while (i < 16) {
            size_t j = 0;
            while (j < 16) {
                acc += m[i][j] + m[j][i];
                if (z == m[i][j]) (void)(zrt_print((zstr){(const uint8_t*)"", 0}));
                j += 1;
            }
            i += 1;
        }
        checksum += (int64_t)acc;
        k += 1;
    }
    printf("%lld\n", (long long)checksum);
    return 0;
}
