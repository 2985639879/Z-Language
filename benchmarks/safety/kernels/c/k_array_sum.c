/* §8.4 方法学 v2：k_array_sum 的手写 C 基线（无安全检查）。
 * 与 Z kernel 功能等价（相同输入/迭代/checksum）；反折叠锚点同样存在，
 * 但用 C 中不可折叠的 runtime 调用取得（与 Z 侧 text.find_naive 锚点同义）。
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
    for (int i = 0; i < 64; i++) xs[i] = i + 1;
    int32_t z = anchor_zero();
    int64_t checksum = 0;
    for (size_t k = 0; k < (size_t)ITERS; k++) {
        int32_t sum = 0;
        for (size_t i = 0; i < 64; i++) {
            sum += xs[i];
            if (z == xs[i]) (void)(zrt_print((zstr){(const uint8_t*)"", 0}));
        }
        checksum += (int64_t)sum;
    }
    printf("%lld\n", (long long)checksum);
    return 0;
}
