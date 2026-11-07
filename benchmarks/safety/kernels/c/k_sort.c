/* §8.4 方法学 v4：k_sort 手写 C 基线（64 元素逆序插入排序，while 形态；无安全检查）。 */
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
    size_t k = 0;
    while (k < (size_t)ITERS) {
        int32_t a[64];
        size_t init = 0;
        while (init < 64) {
            a[init] = (int32_t)(64 - init);
            init += 1;
        }
        size_t i = 1;
        while (i < 64) {
            int32_t key = a[i];
            size_t j = i;
            while (j > 0 && a[j - 1] > key) {
                a[j] = a[j - 1];
                if (z == a[j]) (void)(zrt_print((zstr){(const uint8_t*)"", 0}));
                j -= 1;
            }
            a[j] = key;
            i += 1;
        }
        checksum += (int64_t)(a[0] + a[32] + a[63]);
        k += 1;
    }
    printf("%lld\n", (long long)checksum);
    return 0;
}
