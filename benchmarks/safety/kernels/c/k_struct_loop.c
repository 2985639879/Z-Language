/* §8.4 方法学 v2：k_struct_loop 手写 C 基线（struct 数组字段读改写，无安全检查）。 */
#include <stdint.h>
#include <stdio.h>
#include <stddef.h>
#include "zrt.h"

#ifndef ITERS
#define ITERS 1000
#endif

typedef struct Cell {
    int32_t v;
    int32_t w;
} Cell;

static int32_t anchor_zero(void) {
    zstr h = {(const uint8_t *)"abc", (size_t)3};
    zstr n = {(const uint8_t *)"zzz", (size_t)3};
    ptrdiff_t r = zrt_str_find_naive(h, n);
    return r < 0 ? 0 : (int32_t)r;
}

int main(void) {
    Cell cells[16];
    for (int i = 0; i < 16; i++) {
        cells[i].v = i + 1;
        cells[i].w = i + 2;
    }
    int32_t z = anchor_zero();
    int64_t checksum = 0;
    for (size_t k = 0; k < (size_t)ITERS; k++) {
        for (size_t i = 0; i < 16; i++) {
            cells[i].v = (cells[i].v + cells[i].w + (int32_t)i) % 1000;
            cells[i].w = cells[i].v + 1;
            if (z == cells[i].v) (void)(zrt_print((zstr){(const uint8_t*)"", 0}));
        }
        for (size_t j = 0; j < 16; j++) checksum += (int64_t)cells[j].v;
    }
    printf("%lld\n", (long long)checksum);
    return 0;
}
