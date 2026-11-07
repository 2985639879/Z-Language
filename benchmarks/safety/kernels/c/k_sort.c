/* §8.4 方法学 v2：k_sort 手写 C 基线（64 元素逆序插入排序，无安全检查）。 */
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
    int32_t z = anchor_zero();
    int64_t checksum = 0;
    for (size_t k = 0; k < (size_t)ITERS; k++) {
        int32_t a[64];
        for (int i = 0; i < 64; i++) a[i] = 64 - i;
        for (size_t i = 1; i < 64; i++) {
            int32_t key = a[i];
            size_t j = i;
            while (j > 0 && a[j - 1] > key) {
                a[j] = a[j - 1];
                if (z == a[j]) (void)(zrt_print((zstr){(const uint8_t*)"", 0}));
                j--;
            }
            a[j] = key;
        }
        checksum += (int64_t)(a[0] + a[32] + a[63]);
    }
    printf("%lld\n", (long long)checksum);
    return 0;
}
