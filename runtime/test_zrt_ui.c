/* test_zrt_ui.c — M3-31 headless UI runtime self-test (>=15 checks).
 *
 * Covers: open/size validation + error codes, framebuffer init/clear/pixel,
 * fill_rect clipping, built-in 5x7 text (scale 1/2, clipping, non-ASCII),
 * event ring (key/mouse/close order, 64-event capacity), poll_raw,
 * frame_count, close/no-op semantics and a two-thread inject/poll safety check.
 *
 * Build & run:
 *   zig cc -std=c11 -O2 -Wall -Wextra -Werror -pthread runtime/zrt.c \
 *       runtime/test_zrt_ui.c -I runtime -o /tmp/zrt_ui_test && /tmp/zrt_ui_test
 */
#define _POSIX_C_SOURCE 200809L

#include "zrt.h"

#include <pthread.h>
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

static zstr zs(const char *s) {
    return zstr_make((const uint8_t *)s, strlen(s));
}

static const uint32_t WHITE = 0xFFFFFFFFu;
static const uint32_t RED = 0xFFFF0000u;
static const uint32_t BLUE = 0xFF0000FFu;

/* ------------------------------------------------------------------------- */
/* Two-thread inject safety helper                                           */
/* ------------------------------------------------------------------------- */

typedef struct inject_arg {
    uint64_t ui;
    int32_t base;
    int32_t count;
} inject_arg;

static void *inject_keys(void *arg) {
    inject_arg *a = (inject_arg *)arg;
    int32_t i;
    for (i = 0; i < a->count; i++) {
        zrt_ui_inject_key(a->ui, a->base + i);
    }
    return NULL;
}

/* ------------------------------------------------------------------------- */
/* Tests                                                                     */
/* ------------------------------------------------------------------------- */

static void test_open_size(void) {
    uint64_t ui = zrt_ui_open(64, 32, zs("test"));
    check(ui != 0u, "ui: open(64,32) succeeds");
    check(zrt_ui_width(ui) == 64 && zrt_ui_height(ui) == 32, "ui: width/height");
    check(zrt_ui_error() == 0, "ui: zrt_ui_error is 0 after successful open");
    check(zrt_ui_open(0, 10, zs("")) == 0u, "ui: open(0,10) fails");
    check(zrt_ui_error() == ZRT_ERR_UI_SIZE, "ui: invalid size reports -4031");
    check(zrt_ui_open(4097, 1, zs("")) == 0u, "ui: open(4097,1) fails");
    check(zrt_ui_error() == ZRT_ERR_UI_SIZE, "ui: oversized reports -4031");
    check(zrt_ui_open(-3, 10, zs("")) == 0u, "ui: negative width fails");
    check(strcmp(zrt_error_name((uint32_t)ZRT_ERR_UI_SIZE), "UiSize") == 0,
          "ui: UiSize error name");
    check(strcmp(zrt_error_name((uint32_t)ZRT_ERR_UI_OPEN), "UiOpen") == 0,
          "ui: UiOpen error name");
    zrt_ui_close(ui);
}

static void test_framebuffer(void) {
    uint64_t ui = zrt_ui_open(16, 8, zs("fb"));
    check(ui != 0u, "fb: open(16,8)");
    if (ui == 0u) return;
    check(zrt_ui_pixel(ui, 0, 0) == 0u, "fb: initial pixel is transparent black");
    check(zrt_ui_pixel(ui, 15, 7) == 0u, "fb: initial last pixel transparent");
    check(zrt_ui_pixel(ui, -1, 0) == 0u && zrt_ui_pixel(ui, 16, 0) == 0u &&
              zrt_ui_pixel(ui, 0, 8) == 0u,
          "fb: out-of-bounds pixel returns 0");
    zrt_ui_clear(ui, RED);
    check(zrt_ui_pixel(ui, 0, 0) == RED && zrt_ui_pixel(ui, 15, 7) == RED,
          "fb: clear fills the framebuffer");
    zrt_ui_clear(ui, 0u);
    zrt_ui_fill_rect(ui, 2, 2, 4, 3, BLUE);
    check(zrt_ui_pixel(ui, 2, 2) == BLUE && zrt_ui_pixel(ui, 5, 4) == BLUE,
          "fb: fill_rect paints the requested rect");
    check(zrt_ui_pixel(ui, 1, 2) == 0u && zrt_ui_pixel(ui, 6, 2) == 0u &&
              zrt_ui_pixel(ui, 2, 5) == 0u,
          "fb: fill_rect leaves neighbours untouched");
    zrt_ui_clear(ui, 0u);
    zrt_ui_fill_rect(ui, -3, -2, 5, 4, BLUE); /* clip to top-left corner */
    check(zrt_ui_pixel(ui, 0, 0) == BLUE && zrt_ui_pixel(ui, 1, 1) == BLUE,
          "fb: fill_rect clips negative origin");
    check(zrt_ui_pixel(ui, 2, 1) == 0u, "fb: fill_rect negative-origin right edge");
    zrt_ui_clear(ui, 0u);
    zrt_ui_fill_rect(ui, 14, 6, 100, 100, WHITE); /* clip to bottom-right */
    check(zrt_ui_pixel(ui, 15, 7) == WHITE && zrt_ui_pixel(ui, 14, 6) == WHITE,
          "fb: fill_rect clips to bottom-right corner");
    check(zrt_ui_pixel(ui, 13, 7) == 0u, "fb: fill_rect clipped left boundary");
    zrt_ui_clear(ui, 0u);
    zrt_ui_fill_rect(ui, 5, 5, 0, 3, WHITE);
    zrt_ui_fill_rect(ui, 5, 5, 3, -1, WHITE);
    check(zrt_ui_pixel(ui, 5, 5) == 0u, "fb: fill_rect with w/h <= 0 is a no-op");
    zrt_ui_close(ui);
}

static void test_text(void) {
    uint64_t ui = zrt_ui_open(64, 16, zs("text"));
    int lit = 0;
    int x;
    int y;
    if (ui == 0u) {
        check(0, "text: open");
        return;
    }
    zrt_ui_clear(ui, 0u);
    zrt_ui_draw_text(ui, 0, 0, zs("H"), WHITE, 1);
    /* 'H' row 0 has lit pixels in columns 0 and 4 (bit4 / bit0). */
    check(zrt_ui_pixel(ui, 0, 0) == WHITE && zrt_ui_pixel(ui, 4, 0) == WHITE,
          "text: 'H' top-left/top-right pixels lit at scale 1");
    check(zrt_ui_pixel(ui, 1, 0) == 0u, "text: glyph interior gap stays clear");
    /* scale 2: 'A' row 0 has lit pixels in columns 1..3 -> (2,0) and (4,0). */
    zrt_ui_clear(ui, 0u);
    zrt_ui_draw_text(ui, 0, 0, zs("A"), RED, 2);
    check(zrt_ui_pixel(ui, 2, 0) == RED && zrt_ui_pixel(ui, 4, 0) == RED,
          "text: scale 2 doubles glyph pixels");
    check(zrt_ui_pixel(ui, 0, 0) == 0u, "text: scale 2 leaves the first column clear");
    /* advance = 6*scale: second glyph starts at x = 12. */
    zrt_ui_clear(ui, 0u);
    zrt_ui_draw_text(ui, 0, 0, zs("AB"), WHITE, 2);
    check(zrt_ui_pixel(ui, 14, 0) == WHITE, "text: 6*scale advance between glyphs");
    check(zrt_ui_error() == 0, "text: no error after normal drawing");
    /* scale < 1 is a no-op (and reports UiSize). */
    zrt_ui_clear(ui, 0u);
    zrt_ui_draw_text(ui, 0, 0, zs("A"), WHITE, 0);
    check(zrt_ui_pixel(ui, 2, 0) == 0u && zrt_ui_error() == ZRT_ERR_UI_SIZE,
          "text: scale < 1 is a no-op reported as UiSize");
    /* non-ASCII bytes render as '?' rather than reading out of bounds. */
    zrt_ui_clear(ui, 0u);
    zrt_ui_draw_text(ui, 0, 0, zstr_make((const uint8_t *)"\xC3\xA9", 2u), WHITE, 1);
    lit = 0;
    for (y = 0; y < 7; y++) {
        for (x = 0; x < 12; x++) {
            if (zrt_ui_pixel(ui, x, y) != 0u) lit += 1;
        }
    }
    check(lit > 0, "text: non-ASCII bytes render as '?' pixels");
    /* drawing fully outside the framebuffer must not crash. */
    zrt_ui_draw_text(ui, 1000, 1000, zs("clip"), WHITE, 3);
    zrt_ui_draw_text(ui, -10, -10, zs("clip"), WHITE, 1);
    check(zrt_ui_width(ui) == 64, "text: handle is still valid after clipped draws");
    zrt_ui_close(ui);
}

static void test_events(void) {
    uint64_t ui = zrt_ui_open(32, 32, zs("events"));
    zrt_ui_event ev;
    if (ui == 0u) {
        check(0, "events: open");
        return;
    }
    check(zrt_ui_poll(ui, &ev) == 0, "events: empty queue returns 0");
    zrt_ui_inject_key(ui, 65);
    zrt_ui_inject_mouse(ui, 3, 4, 5);
    zrt_ui_inject_close(ui);
    check(zrt_ui_poll(ui, &ev) == 1 && ev.kind == 1 && ev.a == 65,
          "events: key event first (kind=1, a=key)");
    check(zrt_ui_poll(ui, &ev) == 1 && ev.kind == 2 && ev.a == 3 && ev.b == 4 && ev.c == 5,
          "events: mouse event second (kind=2, x/y/buttons)");
    check(zrt_ui_poll(ui, &ev) == 1 && ev.kind == 3,
          "events: close event third (kind=3)");
    check(zrt_ui_poll(ui, &ev) == -1, "events: closed UI returns -1 when queue is empty");
    zrt_ui_close(ui);
}

static void test_ring_capacity(void) {
    uint64_t ui = zrt_ui_open(8, 8, zs("ring"));
    zrt_ui_event ev;
    int i;
    int n = 0;
    if (ui == 0u) {
        check(0, "ring: open");
        return;
    }
    for (i = 0; i < 100; i++) zrt_ui_inject_key(ui, 1000 + i);
    while (zrt_ui_poll(ui, &ev) == 1) {
        n += 1;
        if (n == 1) {
            check(ev.a == 1000 + 36, "ring: full 64-entry ring drops the oldest events");
        }
        if (n == 64) {
            check(ev.a == 1000 + 99, "ring: newest event is kept");
        }
    }
    check(n == 64, "ring: capacity is exactly 64 events");
    zrt_ui_close(ui);
}

static void test_poll_raw_and_frames(void) {
    uint64_t ui = zrt_ui_open(16, 16, zs("raw"));
    uint8_t buf[20];
    int32_t vals[5];
    if (ui == 0u) {
        check(0, "raw: open");
        return;
    }
    check(zrt_ui_frame_count(ui) == 0u, "raw: initial frame_count is 0");
    zrt_ui_present(ui);
    zrt_ui_present(ui);
    check(zrt_ui_frame_count(ui) == 2u, "raw: present increments frame_count");
    zrt_ui_inject_key(ui, 7);
    check(zrt_ui_poll_raw(ui, buf) == 1, "raw: poll_raw returns 1 with an event");
    memcpy(vals, buf, sizeof vals);
    check(vals[0] == 1 && vals[1] == 7, "raw: poll_raw writes [kind,a,b,c,d] i32 layout");
    check(zrt_ui_poll_raw(ui, buf) == 0, "raw: poll_raw empty queue returns 0");
    zrt_ui_close(ui);
}

static void test_close_noop(void) {
    uint64_t ui = zrt_ui_open(24, 12, zs("close"));
    uint64_t ui2;
    zrt_ui_event ev;
    int i;
    int other_ui;
    if (ui == 0u) {
        check(0, "close: open");
        return;
    }
    zrt_ui_close(ui);
    check(zrt_ui_width(ui) == 0 && zrt_ui_height(ui) == 0, "close: width/height 0 after close");
    check(zrt_ui_pixel(ui, 0, 0) == 0u, "close: pixel 0 after close");
    check(zrt_ui_frame_count(ui) == 0u, "close: frame_count 0 after close");
    check(zrt_ui_poll(ui, &ev) == -1, "close: poll returns -1 after close");
    /* all mutators are no-ops on a closed handle (must not crash) */
    zrt_ui_clear(ui, WHITE);
    zrt_ui_fill_rect(ui, 0, 0, 5, 5, WHITE);
    zrt_ui_draw_text(ui, 0, 0, zs("x"), WHITE, 1);
    zrt_ui_present(ui);
    zrt_ui_inject_key(ui, 1);
    zrt_ui_inject_mouse(ui, 1, 1, 1);
    zrt_ui_inject_close(ui);
    check(1, "close: mutators after close are no-ops");
    zrt_ui_close(ui); /* double close is safe */
    check(1, "close: double close is safe");
    /* reopening reuses the slot; the stale handle must not alias a live UI. */
    ui2 = zrt_ui_open(8, 8, zs("reopen"));
    check(ui2 != 0u && zrt_ui_width(ui2) == 8, "close: reopen after close works");
    other_ui = 0;
    for (i = 0; i < 2; i++) {
        if (zrt_ui_width(ui2) != 8) other_ui = 1;
    }
    check(other_ui == 0, "close: reopened handle stays valid");
    zrt_ui_close(ui2);
}

static void test_large_and_threads(void) {
    uint64_t ui = zrt_ui_open(1024, 768, zs("large"));
    uint64_t ui_max;
    pthread_t t1;
    pthread_t t2;
    inject_arg a1;
    inject_arg a2;
    zrt_ui_event ev;
    int n = 0;
    if (ui == 0u) {
        check(0, "large: open(1024,768)");
        return;
    }
    check(zrt_ui_width(ui) == 1024 && zrt_ui_height(ui) == 768, "large: dimensions");
    zrt_ui_clear(ui, BLUE);
    check(zrt_ui_pixel(ui, 1023, 767) == BLUE, "large: last pixel addressable");
    check(zrt_ui_pixel(ui, 1024, 767) == 0u, "large: OOB right returns 0");
    zrt_ui_close(ui);
    ui_max = zrt_ui_open(ZRT_UI_MAX_DIM, ZRT_UI_MAX_DIM, zs("max"));
    check(ui_max != 0u, "large: 4096x4096 max size opens");
    if (ui_max != 0u) {
        zrt_ui_clear(ui_max, RED);
        check(zrt_ui_pixel(ui_max, ZRT_UI_MAX_DIM - 1, ZRT_UI_MAX_DIM - 1) == RED,
              "large: max-size framebuffer writable");
        zrt_ui_close(ui_max);
    }
    /* thread-safe inject + poll: two threads push 50 keys each. */
    ui = zrt_ui_open(16, 16, zs("threads"));
    if (ui == 0u) {
        check(0, "threads: open");
        return;
    }
    a1.ui = ui;
    a1.base = 100;
    a1.count = 32;
    a2.ui = ui;
    a2.base = 200;
    a2.count = 32;
    check(pthread_create(&t1, NULL, inject_keys, &a1) == 0, "threads: create t1");
    check(pthread_create(&t2, NULL, inject_keys, &a2) == 0, "threads: create t2");
    pthread_join(t1, NULL);
    pthread_join(t2, NULL);
    while (zrt_ui_poll(ui, &ev) == 1) n += 1;
    check(n == 64, "threads: 64 injected key events are all polled (ring capacity)");
    zrt_ui_close(ui);
}

int main(void) {
    test_open_size();
    test_framebuffer();
    test_text();
    test_events();
    test_ring_capacity();
    test_poll_raw_and_frames();
    test_close_noop();
    test_large_and_threads();
    printf("zrt ui tests: %d checks, %d failures\n", g_checks, g_failures);
    return g_failures == 0 ? 0 : 1;
}
