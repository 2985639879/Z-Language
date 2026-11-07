/* §8.4 方法学 v4：k_array_sum 的手写 C 基线（无安全检查）。
 * 与 Z kernel 功能等价、与 Z 生成 C **同形 while 循环**（M2-22 循环形态对齐），
 * 反折叠锚点同形：`if (z == x) (void)(zrt_print((zstr){(const uint8_t*)"", 0}));`。
 * 编译：zig cc -O2 ... -DITERS=<n> -I runtime；链接同一 runtime 对象。 */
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
    int32_t xs[64];
    size_t init = 0;
    while (init < 64) {
        xs[init] = (int32_t)(init + 1);
        init += 1;
    }
    int32_t z = anchor_zero();
    int64_t checksum = 0;
    size_t k = 0;
    while (k < (size_t)ITERS) {
        int32_t sum = 0;
        size_t i = 0;
        while (i < 64) {
            sum += xs[i];
            if (z == xs[i]) (void)(zrt_print((zstr){(const uint8_t*)"", 0}));
            i += 1;
        }
        checksum += (int64_t)sum;
        k += 1;
    }
    printf("%lld\n", (long long)checksum);
    return 0;
}
