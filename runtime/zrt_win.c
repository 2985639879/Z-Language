/* zrt_win.c — Windows runtime subset for Z programs (M3-76).
 *
 * The POSIX runtime (zrt.c) cannot build for x86_64-windows-gnu: it includes
 * <pthread.h>, <unistd.h> and <arpa/inet.h>. Rather than porting 6.5k lines in one
 * step, this file implements the subset a Windows Z program needs today — memory,
 * panic/checked-arithmetic reporting, strings, stdio, argv and the UI contract —
 * on top of Win32, including a real window backend for `zrt_ui_*` (GDI).
 *
 * Scope (honest): no networking, no threads/spawn, no files beyond what is here.
 * Those stay Linux-only until the POSIX layer is ported.
 */
#include <windows.h>
#include <bcrypt.h>
#include "zrt.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* ------------------------------------------------------------------------- */
/* Memory                                                                    */
/* ------------------------------------------------------------------------- */

static uint64_t g_alloc_count = 0;
static uint64_t g_alloc_bytes = 0;

void *zrt_alloc(size_t n) {
    if (n == 0) n = 1;
    void *p = malloc(n);
    if (p != NULL) {
        g_alloc_count += 1;
        g_alloc_bytes += (uint64_t)n;
    }
    return p;
}

void zrt_free(void *p, size_t n) {
    (void)n;
    free(p);
}

void *zrt_realloc(void *p, size_t old_n, size_t new_n) {
    (void)old_n;
    if (new_n == 0) new_n = 1;
    void *q = realloc(p, new_n);
    if (q != NULL) {
        g_alloc_count += 1;
        g_alloc_bytes += (uint64_t)new_n;
    }
    return q;
}

/* ------------------------------------------------------------------------- */
/* Panic / errors                                                            */
/* ------------------------------------------------------------------------- */

void zrt_panic(zstr msg) {
    fwrite(msg.ptr, 1, msg.len, stderr);
    fputc('\n', stderr);
    fflush(stderr);
    ExitProcess(101);
}

void zrt_panic_bounds(void) {
    fputs("z panic: index out of bounds\n", stderr);
    fflush(stderr);
    ExitProcess(102);
}

void zrt_panic_overflow(void) {
    fputs("z panic: integer overflow\n", stderr);
    fflush(stderr);
    ExitProcess(103);
}

void zrt_panic_arithmetic(const char *what) {
    fprintf(stderr, "z panic: %s\n", what ? what : "arithmetic error");
    fflush(stderr);
    ExitProcess(104);
}

/* ------------------------------------------------------------------------- */
/* Strings + stdout                                                          */
/* ------------------------------------------------------------------------- */

zstr zrt_str_make(uint8_t *ptr, size_t len) {
    zstr s;
    s.ptr = ptr;
    s.len = len;
    return s;
}

void zrt_print(zstr s) {
    fwrite(s.ptr, 1, s.len, stdout);
}

void zrt_println(zstr s) {
    fwrite(s.ptr, 1, s.len, stdout);
    fputc('\n', stdout);
}

void zrt_flush(void) {
    fflush(stdout);
}


void zrt_print_i(int64_t v) { printf("%lld", (long long)v); }
void zrt_print_u(uint64_t v) { printf("%llu", (unsigned long long)v); }
void zrt_print_f(double v) { printf("%g", v); }
void zrt_print_b(bool v) { fputs(v ? "true" : "false", stdout); }
void zrt_print_ch(char v) { fputc(v, stdout); }

void zrt_eprint(zstr s) { fwrite(s.ptr, 1, s.len, stderr); }
void zrt_eprintln(zstr s) {
    fwrite(s.ptr, 1, s.len, stderr);
    fputc('\n', stderr);
}

void zrt_uncaught_error(uint32_t code) {
    fprintf(stderr, "z: uncaught error: code %u\n", code);
    fflush(stderr);
}

/* Allocation accounting (§9.4): counters only, kept simple on Windows. */
uint64_t zrt_alloc_count(void) { return g_alloc_count; }
uint64_t zrt_alloc_bytes(void) { return g_alloc_bytes; }
void zrt_alloc_reset(void) {
    g_alloc_count = 0;
    g_alloc_bytes = 0;
}

void zrt_exit(int32_t code) {
    fflush(stdout);
    ExitProcess((UINT)code);
}

/* argv: the compiler emits `int main(int argc, char** argv)`; the Z runtime API
 * mirrors argc/argv for std.process. */
static int g_argc = 0;
static char **g_argv = NULL;

void zrt_set_args(int argc, char **argv) {
    g_argc = argc;
    g_argv = argv;
}

size_t zrt_argc(void) { return (size_t)g_argc; }

zstr zrt_arg(size_t i) {
    if (g_argv == NULL || i >= (size_t)g_argc) {
        return zrt_str_make((uint8_t *)"", 0);
    }
    const char *a = g_argv[i];
    return zrt_str_make((uint8_t *)a, strlen(a));
}

/* ------------------------------------------------------------------------- */
/* UI contract: a real Win32 window backend (M3-76)                          */
/* ------------------------------------------------------------------------- */

#define ZRT_UI_MAX 8

typedef struct {
    int used;
    HWND hwnd;
    HDC memdc;
    HBITMAP bmp;
    void *bits;          /* 0xAARRGGBB framebuffer */
    int32_t w, h;
    uint64_t frames;
    /* pending events (ring of 64) */
    zrt_ui_event evq[64];
    int ev_head, ev_tail;
    int32_t inject_close;
    int key_queue[64];
    int key_head, key_tail;
    int mouse_queue[64];
    int mouse_head, mouse_tail;
} zrt_win_ui;

static zrt_win_ui g_ui[ZRT_UI_MAX];
static int32_t g_ui_err = 0;
static int g_ui_class_registered = 0;
static const char *g_ui_class = "ZLangWindowClass";

static zrt_win_ui *ui_get(uint64_t h) {
    if (h == 0 || h > ZRT_UI_MAX) return NULL;
    zrt_win_ui *u = &g_ui[h - 1];
    if (!u->used) return NULL;
    return u;
}

static void ui_push(zrt_win_ui *u, int kind, int a, int b, int c, int d) {
    int next = (u->ev_tail + 1) % 64;
    if (next == u->ev_head) return; /* full: drop */
    u->evq[u->ev_tail].kind = kind;
    u->evq[u->ev_tail].a = a;
    u->evq[u->ev_tail].b = b;
    u->evq[u->ev_tail].c = c;
    u->evq[u->ev_tail].d = d;
    u->ev_tail = next;
}

static zrt_win_ui *ui_from_hwnd(HWND hwnd) {
    int i;
    for (i = 0; i < ZRT_UI_MAX; i++) {
        if (g_ui[i].used && g_ui[i].hwnd == hwnd) return &g_ui[i];
    }
    return NULL;
}

static void ui_blit(zrt_win_ui *u) {
    if (!u->used || u->hwnd == NULL || u->bits == NULL) return;
    PAINTSTRUCT ps;
    HDC dc = BeginPaint(u->hwnd, &ps);
    if (dc != NULL) {
        BITMAPINFO bi;
        memset(&bi, 0, sizeof(bi));
        bi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
        bi.bmiHeader.biWidth = u->w;
        bi.bmiHeader.biHeight = -u->h; /* top-down */
        bi.bmiHeader.biPlanes = 1;
        bi.bmiHeader.biBitCount = 32;
        bi.bmiHeader.biCompression = BI_RGB;
        StretchDIBits(dc, 0, 0, u->w, u->h, 0, 0, u->w, u->h, u->bits, &bi, DIB_RGB_COLORS, SRCCOPY);
        EndPaint(u->hwnd, &ps);
    }
}

static LRESULT CALLBACK ui_wndproc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    zrt_win_ui *u = ui_from_hwnd(hwnd);
    switch (msg) {
    case WM_PAINT:
        if (u != NULL) ui_blit(u);
        else {
            PAINTSTRUCT ps;
            HDC dc = BeginPaint(hwnd, &ps);
            EndPaint(hwnd, &ps);
            (void)dc;
        }
        return 0;
    case WM_CLOSE:
        if (u != NULL) ui_push(u, 3, 0, 0, 0, 0);
        DestroyWindow(hwnd);
        return 0;
    case WM_DESTROY:
        if (u != NULL) {
            u->hwnd = NULL;
            ui_push(u, 3, 0, 0, 0, 0);
        }
        return 0;
    case WM_KEYDOWN:
        if (u != NULL) {
            int next = (u->key_tail + 1) % 64;
            if (next != u->key_head) {
                u->key_queue[u->key_tail] = (int)wp;
                u->key_tail = next;
            }
        }
        return 0;
    case WM_LBUTTONDOWN:
    case WM_MOUSEMOVE:
    case WM_LBUTTONUP:
        if (u != NULL) {
            int next = (u->mouse_tail + 1) % 64;
            if (next != u->mouse_head) {
                int buttons = (msg == WM_LBUTTONDOWN) ? 1 : 0;
                u->mouse_queue[u->mouse_tail] = ((int)(short)LOWORD(lp)) | (((int)(short)HIWORD(lp)) << 16) | (buttons << 30);
                u->mouse_tail = next;
            }
        }
        return 0;
    default:
        break;
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

uint64_t zrt_ui_open(int32_t w, int32_t h, zstr title) {
    if (w <= 0 || h <= 0 || w > 8192 || h > 8192) {
        g_ui_err = ZRT_ERR_UI_SIZE;
        return 0;
    }
    int slot = -1;
    int i;
    for (i = 0; i < ZRT_UI_MAX; i++) {
        if (!g_ui[i].used) { slot = i; break; }
    }
    if (slot < 0) {
        g_ui_err = ZRT_ERR_UI_OPEN;
        return 0;
    }
    if (!g_ui_class_registered) {
        WNDCLASSA wc;
        memset(&wc, 0, sizeof(wc));
        wc.lpfnWndProc = ui_wndproc;
        wc.hInstance = GetModuleHandleA(NULL);
        wc.hCursor = LoadCursorA(NULL, (LPCSTR)IDC_ARROW);
        wc.hbrBackground = (HBRUSH)GetStockObject(BLACK_BRUSH);
        wc.lpszClassName = g_ui_class;
        if (!RegisterClassA(&wc)) {
            g_ui_err = ZRT_ERR_UI_OPEN;
            return 0;
        }
        g_ui_class_registered = 1;
    }
    char titlebuf[512];
    size_t tl = title.len < sizeof(titlebuf) - 1 ? title.len : sizeof(titlebuf) - 1;
    if (title.ptr != NULL) memcpy(titlebuf, title.ptr, tl);
    titlebuf[tl] = 0;

    zrt_win_ui *u = &g_ui[slot];
    memset(u, 0, sizeof(*u));
    u->w = w;
    u->h = h;
    u->hwnd = CreateWindowExA(0, g_ui_class, titlebuf, WS_OVERLAPPEDWINDOW, CW_USEDEFAULT, CW_USEDEFAULT,
                              w + 16, h + 39, NULL, NULL, GetModuleHandleA(NULL), NULL);
    if (u->hwnd == NULL) {
        g_ui_err = ZRT_ERR_UI_OPEN;
        return 0;
    }
    HDC screen = GetDC(NULL);
    u->memdc = CreateCompatibleDC(screen);
    BITMAPINFO bi;
    memset(&bi, 0, sizeof(bi));
    bi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    bi.bmiHeader.biWidth = w;
    bi.bmiHeader.biHeight = -h;
    bi.bmiHeader.biPlanes = 1;
    bi.bmiHeader.biBitCount = 32;
    bi.bmiHeader.biCompression = BI_RGB;
    u->bmp = CreateDIBSection(screen, &bi, DIB_RGB_COLORS, &u->bits, NULL, 0);
    ReleaseDC(NULL, screen);
    if (u->memdc == NULL || u->bmp == NULL || u->bits == NULL) {
        g_ui_err = ZRT_ERR_UI_OPEN;
        return 0;
    }
    SelectObject(u->memdc, u->bmp);
    u->used = 1;
    ShowWindow(u->hwnd, SW_SHOW);
    UpdateWindow(u->hwnd);
    g_ui_err = 0;
    return (uint64_t)(slot + 1);
}

void zrt_ui_close(uint64_t ui) {
    zrt_win_ui *u = ui_get(ui);
    if (u == NULL) return;
    if (u->hwnd != NULL) DestroyWindow(u->hwnd);
    if (u->memdc != NULL) DeleteDC(u->memdc);
    if (u->bmp != NULL) DeleteObject(u->bmp);
    memset(u, 0, sizeof(*u));
}

int32_t zrt_ui_width(uint64_t ui) {
    zrt_win_ui *u = ui_get(ui);
    return u ? u->w : 0;
}

int32_t zrt_ui_height(uint64_t ui) {
    zrt_win_ui *u = ui_get(ui);
    return u ? u->h : 0;
}

void zrt_ui_clear(uint64_t ui, uint32_t rgba) {
    zrt_win_ui *u = ui_get(ui);
    if (u == NULL || u->bits == NULL) return;
    uint32_t *px = (uint32_t *)u->bits;
    size_t n = (size_t)u->w * (size_t)u->h;
    size_t i;
    for (i = 0; i < n; i++) px[i] = rgba;
}

void zrt_ui_fill_rect(uint64_t ui, int32_t x, int32_t y, int32_t w, int32_t h, uint32_t rgba) {
    zrt_win_ui *u = ui_get(ui);
    if (u == NULL || u->bits == NULL) return;
    uint32_t *px = (uint32_t *)u->bits;
    int32_t yy, xx;
    for (yy = y; yy < y + h; yy++) {
        if (yy < 0 || yy >= u->h) continue;
        for (xx = x; xx < x + w; xx++) {
            if (xx < 0 || xx >= u->w) continue;
            px[(size_t)yy * (size_t)u->w + (size_t)xx] = rgba;
        }
    }
}

void zrt_ui_draw_text(uint64_t ui, int32_t x, int32_t y, zstr s, uint32_t rgba, int32_t scale) {
    zrt_win_ui *u = ui_get(ui);
    if (u == NULL || u->memdc == NULL) return;
    int32_t px = 10 * (scale > 0 ? scale : 1);
    HFONT font = CreateFontA(-px, 0, 0, 0, FW_NORMAL, 0, 0, 0, DEFAULT_CHARSET, OUT_DEFAULT_PRECIS,
                             CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY, DEFAULT_PITCH | FF_DONTCARE, "Consolas");
    HGDIOBJ old = NULL;
    if (font != NULL) old = SelectObject(u->memdc, font);
    SetBkMode(u->memdc, TRANSPARENT);
    SetTextColor(u->memdc, RGB((rgba >> 16) & 0xFF, (rgba >> 8) & 0xFF, rgba & 0xFF));
    if (s.ptr != NULL && s.len > 0) {
        char stack[1024];
        size_t n = s.len < sizeof(stack) - 1 ? s.len : sizeof(stack) - 1;
        memcpy(stack, s.ptr, n);
        stack[n] = 0;
        TextOutA(u->memdc, x, y, stack, (int)n);
    }
    if (font != NULL) {
        SelectObject(u->memdc, old);
        DeleteObject(font);
    }
}

uint32_t zrt_ui_pixel(uint64_t ui, int32_t x, int32_t y) {
    zrt_win_ui *u = ui_get(ui);
    if (u == NULL || u->bits == NULL) return 0;
    if (x < 0 || y < 0 || x >= u->w || y >= u->h) return 0;
    uint32_t *px = (uint32_t *)u->bits;
    return px[(size_t)y * (size_t)u->w + (size_t)x];
}

void zrt_ui_present(uint64_t ui) {
    zrt_win_ui *u = ui_get(ui);
    if (u == NULL || u->hwnd == NULL) return;
    u->frames += 1;
    InvalidateRect(u->hwnd, NULL, FALSE);
    UpdateWindow(u->hwnd);
}

/* Non-blocking: pumps pending Win32 messages, returns 1 when an event was written. */
int32_t zrt_ui_poll_raw(uint64_t ui, uint8_t *out) {
    zrt_win_ui *u = ui_get(ui);
    if (u == NULL) {
        g_ui_err = ZRT_ERR_UI_HANDLE;
        return -1;
    }
    if (out == NULL) {
        g_ui_err = ZRT_ERR_UI_EVENT;
        return -1;
    }
    MSG msg;
    while (PeekMessageA(&msg, NULL, 0, 0, PM_REMOVE)) {
        TranslateMessage(&msg);
        DispatchMessageA(&msg);
    }
    if (u->key_head != u->key_tail) {
        int k = u->key_queue[u->key_head];
        u->key_head = (u->key_head + 1) % 64;
        ui_push(u, 1, k, 0, 0, 0);
    }
    if (u->mouse_head != u->mouse_tail) {
        int m = u->mouse_queue[u->mouse_head];
        u->mouse_head = (u->mouse_head + 1) % 64;
        ui_push(u, 2, m & 0xFFFF, (m >> 16) & 0x3FFF, (m >> 30) & 1, 0);
    }
    if (u->inject_close) {
        u->inject_close = 0;
        ui_push(u, 3, 0, 0, 0, 0);
    }
    if (u->ev_head == u->ev_tail) return 0;
    int32_t *dst = (int32_t *)out;
    dst[0] = u->evq[u->ev_head].kind;
    dst[1] = u->evq[u->ev_head].a;
    dst[2] = u->evq[u->ev_head].b;
    dst[3] = u->evq[u->ev_head].c;
    dst[4] = u->evq[u->ev_head].d;
    u->ev_head = (u->ev_head + 1) % 64;
    return 1;
}

void zrt_ui_inject_key(uint64_t ui, int32_t key) {
    zrt_win_ui *u = ui_get(ui);
    if (u == NULL) return;
    int next = (u->key_tail + 1) % 64;
    if (next != u->key_head) {
        u->key_queue[u->key_tail] = key;
        u->key_tail = next;
    }
}

void zrt_ui_inject_mouse(uint64_t ui, int32_t x, int32_t y, int32_t buttons) {
    zrt_win_ui *u = ui_get(ui);
    if (u == NULL) return;
    int next = (u->mouse_tail + 1) % 64;
    if (next != u->mouse_head) {
        u->mouse_queue[u->mouse_tail] = (x & 0xFFFF) | ((y & 0x3FFF) << 16) | ((buttons & 1) << 30);
        u->mouse_tail = next;
    }
}

void zrt_ui_inject_close(uint64_t ui) {
    zrt_win_ui *u = ui_get(ui);
    if (u == NULL) return;
    u->inject_close = 1;
}

uint64_t zrt_ui_frame_count(uint64_t ui) {
    zrt_win_ui *u = ui_get(ui);
    return u ? u->frames : 0;
}

int32_t zrt_ui_error(void) { return g_ui_err; }

int32_t zrt_ui_mode(void) { return 1; } /* 1 = real window backend */

/* ------------------------------------------------------------------------- */
/* Error-name registry (§6): same table shape as the POSIX runtime.          */
/* ------------------------------------------------------------------------- */

#define ZRT_WIN_MAX_ERRORS 512u
static zrt_error_entry g_errors[ZRT_WIN_MAX_ERRORS];
static size_t g_error_count = 0;

void zrt_register_errors(const zrt_error_entry *entries, size_t n) {
    size_t i;
    if (entries == NULL) return;
    for (i = 0; i < n && g_error_count < ZRT_WIN_MAX_ERRORS; i++) {
        g_errors[g_error_count].code = entries[i].code;
        g_errors[g_error_count].name = entries[i].name;
        g_error_count++;
    }
}

const char *zrt_error_name(uint32_t code) {
    size_t i;
    if (code == ZRT_ERR_OUT_OF_MEMORY) return "OutOfMemory";
    if (code == ZRT_ERR_CANCELLED) return "cancelled";
    if (code == ZRT_ERR_THREAD_LIMIT) return "ThreadLimit";
    if (code == ZRT_ERR_SPAWN_FAILED) return "SpawnFailed";
    if (code == ZRT_ERR_CHAN_CLOSED) return "ChannelClosed";
    if (code == ZRT_ERR_WOULD_BLOCK) return "WouldBlock";
    if (code == ZRT_ERR_CHAN_INVALID) return "ChannelInvalid";
    for (i = 0; i < g_error_count; i++) {
        if (g_errors[i].code == code) return g_errors[i].name;
    }
    return "error";
}

/* ------------------------------------------------------------------------- */
/* String search + module static slots                                       */
/* ------------------------------------------------------------------------- */

static size_t win_find_naive(const uint8_t *hay, size_t hlen, const uint8_t *needle, size_t nlen) {
    size_t i;
    if (nlen == 0) return 0;
    if (nlen > hlen) return (size_t)-1;
    for (i = 0; i + nlen <= hlen; i++) {
        if (memcmp(hay + i, needle, nlen) == 0) return i;
    }
    return (size_t)-1;
}

ptrdiff_t zrt_str_find_naive(zstr hay, zstr needle) {
    size_t r = win_find_naive(hay.ptr, hay.len, needle.ptr, needle.len);
    return r == (size_t)-1 ? (ptrdiff_t)-1 : (ptrdiff_t)r;
}

ptrdiff_t zrt_str_find_simd(zstr hay, zstr needle) {
    /* No SIMD path in the Windows runtime yet: same result, scalar search. */
    return zrt_str_find_naive(hay, needle);
}

size_t zrt_str_find_naive_at(const uint8_t *hay, size_t hlen, const uint8_t *needle, size_t nlen, size_t start) {
    if (start > hlen) return (size_t)-1;
    size_t r = win_find_naive(hay + start, hlen - start, needle, nlen);
    return r == (size_t)-1 ? (size_t)-1 : r + start;
}

size_t zrt_str_find_at(const uint8_t *hay, size_t hlen, const uint8_t *needle, size_t nlen, size_t start) {
    return zrt_str_find_naive_at(hay, hlen, needle, nlen, start);
}

ptrdiff_t zrt_find(zstr hay, zstr needle) { return zrt_str_find_naive(hay, needle); }

ptrdiff_t zrt_find_from(zstr hay, zstr needle, size_t start) {
    size_t r = zrt_str_find_naive_at(hay.ptr, hay.len, needle.ptr, needle.len, start);
    return r == (size_t)-1 ? (ptrdiff_t)-1 : (ptrdiff_t)r;
}

/* Module-level statics (`static mut` in Z) live in numbered slots. */
#define ZRT_WIN_MAX_SLOTS 512
static uint64_t g_slots[ZRT_WIN_MAX_SLOTS];

uint64_t zrt_static_slot_get(int32_t slot) {
    if (slot < 0 || slot >= ZRT_WIN_MAX_SLOTS) return 0;
    return g_slots[slot];
}

uint64_t zrt_static_slot_set(int32_t slot, uint64_t value) {
    if (slot < 0 || slot >= ZRT_WIN_MAX_SLOTS) return 0;
    uint64_t prev = g_slots[slot];
    g_slots[slot] = value;
    return prev;
}

/* ------------------------------------------------------------------------- */
/* Atomics (§7): C11 atomics, supported by clang for the mingw target too.   */
/* ------------------------------------------------------------------------- */

#include <stdatomic.h>

zrt_atomic_i32 zrt_atomic_i32_new(int32_t value) { return value; }
int32_t zrt_atomic_i32_add(zrt_atomic_i32 *a, int32_t value) {
    return atomic_fetch_add_explicit((_Atomic int32_t *)a, value, memory_order_seq_cst);
}
int32_t zrt_atomic_i32_sub(zrt_atomic_i32 *a, int32_t value) {
    return atomic_fetch_sub_explicit((_Atomic int32_t *)a, value, memory_order_seq_cst);
}
int32_t zrt_atomic_i32_load(zrt_atomic_i32 *a) {
    return atomic_load_explicit((_Atomic int32_t *)a, memory_order_seq_cst);
}
void zrt_atomic_i32_store(zrt_atomic_i32 *a, int32_t value) {
    atomic_store_explicit((_Atomic int32_t *)a, value, memory_order_seq_cst);
}
int32_t zrt_atomic_i32_xchg(zrt_atomic_i32 *a, int32_t value) {
    return atomic_exchange_explicit((_Atomic int32_t *)a, value, memory_order_seq_cst);
}
bool zrt_atomic_i32_cas(zrt_atomic_i32 *a, int32_t expected, int32_t desired) {
    return atomic_compare_exchange_strong_explicit((_Atomic int32_t *)a, &expected, desired,
                                                   memory_order_seq_cst, memory_order_seq_cst);
}

zrt_atomic_i64 zrt_atomic_i64_new(int64_t value) { return value; }
int64_t zrt_atomic_i64_add(zrt_atomic_i64 *a, int64_t value) {
    return atomic_fetch_add_explicit((_Atomic int64_t *)a, value, memory_order_seq_cst);
}
int64_t zrt_atomic_i64_sub(zrt_atomic_i64 *a, int64_t value) {
    return atomic_fetch_sub_explicit((_Atomic int64_t *)a, value, memory_order_seq_cst);
}
int64_t zrt_atomic_i64_load(zrt_atomic_i64 *a) {
    return atomic_load_explicit((_Atomic int64_t *)a, memory_order_seq_cst);
}
void zrt_atomic_i64_store(zrt_atomic_i64 *a, int64_t value) {
    atomic_store_explicit((_Atomic int64_t *)a, value, memory_order_seq_cst);
}
int64_t zrt_atomic_i64_xchg(zrt_atomic_i64 *a, int64_t value) {
    return atomic_exchange_explicit((_Atomic int64_t *)a, value, memory_order_seq_cst);
}
bool zrt_atomic_i64_cas(zrt_atomic_i64 *a, int64_t expected, int64_t desired) {
    return atomic_compare_exchange_strong_explicit((_Atomic int64_t *)a, &expected, desired,
                                                   memory_order_seq_cst, memory_order_seq_cst);
}

zrt_atomic_bool zrt_atomic_bool_new(bool value) { return value; }
zrt_atomic_bool zrt_atomic_bool_add(zrt_atomic_bool *a, bool value) {
    (void)value;
    return atomic_load_explicit((_Atomic bool *)a, memory_order_seq_cst);
}
bool zrt_atomic_bool_load(zrt_atomic_bool *a) {
    return atomic_load_explicit((_Atomic bool *)a, memory_order_seq_cst);
}
void zrt_atomic_bool_store(zrt_atomic_bool *a, bool value) {
    atomic_store_explicit((_Atomic bool *)a, value, memory_order_seq_cst);
}
bool zrt_atomic_bool_cas(zrt_atomic_bool *a, bool expected, bool desired) {
    return atomic_compare_exchange_strong_explicit((_Atomic bool *)a, &expected, desired,
                                                   memory_order_seq_cst, memory_order_seq_cst);
}

/* ------------------------------------------------------------------------- */
/* Mutex / condvar (§7): Win32 critical sections + condition variables.      */
/* ------------------------------------------------------------------------- */

#define ZRT_WIN_MAX_SYNC 256

static CRITICAL_SECTION g_mutex[ZRT_WIN_MAX_SYNC];
static CONDITION_VARIABLE g_cond[ZRT_WIN_MAX_SYNC];
static int g_mutex_used[ZRT_WIN_MAX_SYNC];
static int g_cond_used[ZRT_WIN_MAX_SYNC];

zrt_mutex_handle zrt_mutex_new(void) {
    int i;
    for (i = 0; i < ZRT_WIN_MAX_SYNC; i++) {
        if (!g_mutex_used[i]) {
            InitializeCriticalSection(&g_mutex[i]);
            g_mutex_used[i] = 1;
            return (zrt_mutex_handle)(i + 1);
        }
    }
    return 0;
}

zrt_mutex_handle zrt_mutex_init(void) { return zrt_mutex_new(); }

void zrt_mutex_destroy(zrt_mutex_handle handle) {
    if (handle == 0 || handle > ZRT_WIN_MAX_SYNC) return;
    int i = (int)handle - 1;
    if (!g_mutex_used[i]) return;
    DeleteCriticalSection(&g_mutex[i]);
    g_mutex_used[i] = 0;
}

void zrt_mutex_lock(zrt_mutex_handle handle) {
    if (handle == 0 || handle > ZRT_WIN_MAX_SYNC) return;
    EnterCriticalSection(&g_mutex[(int)handle - 1]);
}

bool zrt_mutex_try_lock(zrt_mutex_handle handle) {
    if (handle == 0 || handle > ZRT_WIN_MAX_SYNC) return false;
    return TryEnterCriticalSection(&g_mutex[(int)handle - 1]) != 0;
}

void zrt_mutex_unlock(zrt_mutex_handle handle) {
    if (handle == 0 || handle > ZRT_WIN_MAX_SYNC) return;
    LeaveCriticalSection(&g_mutex[(int)handle - 1]);
}

zrt_condvar_handle zrt_condvar_new(void) {
    int i;
    for (i = 0; i < ZRT_WIN_MAX_SYNC; i++) {
        if (!g_cond_used[i]) {
            InitializeConditionVariable(&g_cond[i]);
            g_cond_used[i] = 1;
            return (zrt_condvar_handle)(i + 1);
        }
    }
    return 0;
}

zrt_condvar_handle zrt_condvar_init(void) { return zrt_condvar_new(); }

void zrt_condvar_destroy(zrt_condvar_handle handle) {
    if (handle == 0 || handle > ZRT_WIN_MAX_SYNC) return;
    g_cond_used[(int)handle - 1] = 0;
}

void zrt_condvar_wait(zrt_condvar_handle cond, zrt_mutex_handle mutex) {
    if (cond == 0 || cond > ZRT_WIN_MAX_SYNC || mutex == 0 || mutex > ZRT_WIN_MAX_SYNC) return;
    SleepConditionVariableCS(&g_cond[(int)cond - 1], &g_mutex[(int)mutex - 1], INFINITE);
}

void zrt_condvar_signal(zrt_condvar_handle handle) {
    if (handle == 0 || handle > ZRT_WIN_MAX_SYNC) return;
    WakeConditionVariable(&g_cond[(int)handle - 1]);
}

void zrt_condvar_broadcast(zrt_condvar_handle handle) {
    if (handle == 0 || handle > ZRT_WIN_MAX_SYNC) return;
    WakeAllConditionVariable(&g_cond[(int)handle - 1]);
}

/* ------------------------------------------------------------------------- */
/* Scope / spawn (§7 structured concurrency): Win32 threads.                 */
/* ------------------------------------------------------------------------- */

#define ZRT_WIN_MAX_TASKS 256

typedef struct zrt_win_task {
    HANDLE th;
    void *(*fn)(void *);
    void *args;
    size_t args_size;
} zrt_win_task;

struct zrt_scope {
    zrt_win_task tasks[ZRT_WIN_MAX_TASKS];
    size_t n;
    volatile LONG cancelled;
};

static __declspec(thread) zrt_scope *g_tls_scope = NULL;
static volatile LONG g_thread_count = 0;

zrt_scope *zrt_scope_enter(void) {
    zrt_scope *s = (zrt_scope *)calloc(1, sizeof(zrt_scope));
    if (s == NULL) return NULL;
    g_tls_scope = s;
    return s;
}

typedef struct {
    zrt_scope *scope;
    void *(*fn)(void *);
    void *args;
} zrt_win_tramp;

static DWORD WINAPI zrt_win_tramp_main(LPVOID p) {
    zrt_win_tramp *t = (zrt_win_tramp *)p;
    g_tls_scope = t->scope;
    t->fn(t->args);
    InterlockedDecrement(&g_thread_count);
    free(t);
    return 0;
}

int zrt_spawn(zrt_scope *scope, void *(*fn)(void *), void *args, size_t args_size) {
    if (scope == NULL || fn == NULL) return ZRT_ERR_SPAWN_FAILED;
    if (scope->n >= ZRT_WIN_MAX_TASKS) return ZRT_ERR_THREAD_LIMIT;
    zrt_win_tramp *t = (zrt_win_tramp *)malloc(sizeof(zrt_win_tramp));
    if (t == NULL) return ZRT_ERR_OUT_OF_MEMORY;
    t->scope = scope;
    t->fn = fn;
    t->args = NULL;
    if (args != NULL && args_size > 0) {
        t->args = malloc(args_size);
        if (t->args == NULL) {
            free(t);
            return ZRT_ERR_OUT_OF_MEMORY;
        }
        memcpy(t->args, args, args_size);
    }
    /* hand the copied args to the thread through the trampoline */
    {
        void *copied = t->args;
        zrt_win_task *slot = &scope->tasks[scope->n];
        slot->fn = fn;
        slot->args = copied;
        slot->args_size = args_size;
        slot->th = CreateThread(NULL, 0, zrt_win_tramp_main, t, 0, NULL);
        if (slot->th == NULL) {
            free(copied);
            free(t);
            return ZRT_ERR_SPAWN_FAILED;
        }
        scope->n += 1;
    }
    InterlockedIncrement(&g_thread_count);
    return 0;
}

int zrt_detach_spawn(void *(*fn)(void *), void *args, size_t args_size) {
    zrt_scope *tmp = zrt_scope_enter();
    int rc = zrt_spawn(tmp, fn, args, args_size);
    if (rc != 0) return rc;
    /* detached: drop the handle so nobody joins it */
    CloseHandle(tmp->tasks[tmp->n - 1].th);
    tmp->tasks[tmp->n - 1].th = NULL;
    tmp->n -= 1;
    return 0;
}

int zrt_scope_leave(zrt_scope *scope) {
    size_t i;
    if (scope == NULL) return 0;
    for (i = 0; i < scope->n; i++) {
        if (scope->tasks[i].th != NULL) {
            WaitForSingleObject(scope->tasks[i].th, INFINITE);
            CloseHandle(scope->tasks[i].th);
            if (scope->tasks[i].args != NULL) free(scope->tasks[i].args);
        }
    }
    free(scope);
    if (g_tls_scope == scope) g_tls_scope = NULL;
    return 0;
}

void zrt_scope_cancel(zrt_scope *scope) {
    if (scope == NULL) return;
    InterlockedExchange(&scope->cancelled, 1);
}

int zrt_check_cancelled(void) {
    zrt_scope *s = g_tls_scope;
    if (s == NULL) return 0;
    return InterlockedCompareExchange(&s->cancelled, 0, 0) != 0;
}

int zrt_thread_count(void) { return (int)InterlockedCompareExchange(&g_thread_count, 0, 0); }

uint64_t zrt_thread_id(void) { return (uint64_t)GetCurrentThreadId(); }

/* ------------------------------------------------------------------------- */
/* Random bytes: BCryptGenRandom (system CSPRNG).                            */
/* ------------------------------------------------------------------------- */

int zrt_random_bytes(uint8_t *out, size_t n) {
    if (out == NULL) return ZRT_ERR_NET_IO;
    if (n == 0) return 0;
    if (BCryptGenRandom(NULL, out, (ULONG)n, BCRYPT_USE_SYSTEM_PREFERRED_RNG) != 0) {
        return ZRT_ERR_NET_IO;
    }
    return 0;
}

/* ------------------------------------------------------------------------- */
/* Channels (§7): bounded ring buffer + critical section + condition var.    */
/* ------------------------------------------------------------------------- */

#define ZRT_WIN_MAX_CHAN 128

typedef struct {
    int used;
    CRITICAL_SECTION cs;
    CONDITION_VARIABLE not_empty;
    CONDITION_VARIABLE not_full;
    uint8_t *buf;
    size_t elem_size;
    size_t cap;
    size_t head;
    size_t len;
    int closed;
} zrt_win_chan;

static zrt_win_chan g_chan[ZRT_WIN_MAX_CHAN];

static zrt_win_chan *chan_get(uint64_t h) {
    if (h == 0 || h > ZRT_WIN_MAX_CHAN) return NULL;
    zrt_win_chan *c = &g_chan[h - 1];
    if (!c->used) return NULL;
    return c;
}

uint64_t zrt_chan_new(size_t elem_size, size_t cap) {
    int i;
    if (elem_size == 0 || cap == 0 || cap > 65536) return 0;
    for (i = 0; i < ZRT_WIN_MAX_CHAN; i++) {
        if (!g_chan[i].used) {
            zrt_win_chan *c = &g_chan[i];
            memset(c, 0, sizeof(*c));
            c->buf = (uint8_t *)calloc(cap, elem_size);
            if (c->buf == NULL) return 0;
            InitializeCriticalSection(&c->cs);
            InitializeConditionVariable(&c->not_empty);
            InitializeConditionVariable(&c->not_full);
            c->elem_size = elem_size;
            c->cap = cap;
            c->used = 1;
            return (uint64_t)(i + 1);
        }
    }
    return 0;
}

void zrt_chan_free(uint64_t chan) {
    zrt_win_chan *c = chan_get(chan);
    if (c == NULL) return;
    DeleteCriticalSection(&c->cs);
    free(c->buf);
    memset(c, 0, sizeof(*c));
}

int zrt_chan_send(uint64_t chan, uint8_t *elem) {
    zrt_win_chan *c = chan_get(chan);
    if (c == NULL || elem == NULL) return (int)ZRT_ERR_CHAN_INVALID;
    EnterCriticalSection(&c->cs);
    while (c->len == c->cap && !c->closed) {
        SleepConditionVariableCS(&c->not_full, &c->cs, INFINITE);
    }
    if (c->closed) {
        LeaveCriticalSection(&c->cs);
        return (int)ZRT_ERR_CHAN_CLOSED;
    }
    size_t slot = (c->head + c->len) % c->cap;
    memcpy(c->buf + slot * c->elem_size, elem, c->elem_size);
    c->len += 1;
    WakeConditionVariable(&c->not_empty);
    LeaveCriticalSection(&c->cs);
    return 0;
}

int zrt_chan_recv(uint64_t chan, uint8_t *out) {
    zrt_win_chan *c = chan_get(chan);
    if (c == NULL || out == NULL) return (int)ZRT_ERR_CHAN_INVALID;
    EnterCriticalSection(&c->cs);
    while (c->len == 0 && !c->closed) {
        SleepConditionVariableCS(&c->not_empty, &c->cs, INFINITE);
    }
    if (c->len == 0 && c->closed) {
        LeaveCriticalSection(&c->cs);
        return (int)ZRT_ERR_CHAN_CLOSED;
    }
    memcpy(out, c->buf + c->head * c->elem_size, c->elem_size);
    c->head = (c->head + 1) % c->cap;
    c->len -= 1;
    WakeConditionVariable(&c->not_full);
    LeaveCriticalSection(&c->cs);
    return 0;
}

int zrt_chan_try_send(uint64_t chan, uint8_t *elem) {
    zrt_win_chan *c = chan_get(chan);
    if (c == NULL || elem == NULL) return (int)ZRT_ERR_CHAN_INVALID;
    EnterCriticalSection(&c->cs);
    if (c->closed) {
        LeaveCriticalSection(&c->cs);
        return (int)ZRT_ERR_CHAN_CLOSED;
    }
    if (c->len == c->cap) {
        LeaveCriticalSection(&c->cs);
        return (int)ZRT_ERR_WOULD_BLOCK;
    }
    size_t slot = (c->head + c->len) % c->cap;
    memcpy(c->buf + slot * c->elem_size, elem, c->elem_size);
    c->len += 1;
    WakeConditionVariable(&c->not_empty);
    LeaveCriticalSection(&c->cs);
    return 0;
}

int zrt_chan_try_recv(uint64_t chan, uint8_t *out) {
    zrt_win_chan *c = chan_get(chan);
    if (c == NULL || out == NULL) return (int)ZRT_ERR_CHAN_INVALID;
    EnterCriticalSection(&c->cs);
    if (c->len == 0) {
        int rc = c->closed ? (int)ZRT_ERR_CHAN_CLOSED : (int)ZRT_ERR_WOULD_BLOCK;
        LeaveCriticalSection(&c->cs);
        return rc;
    }
    memcpy(out, c->buf + c->head * c->elem_size, c->elem_size);
    c->head = (c->head + 1) % c->cap;
    c->len -= 1;
    WakeConditionVariable(&c->not_full);
    LeaveCriticalSection(&c->cs);
    return 0;
}

void zrt_chan_close(uint64_t chan) {
    zrt_win_chan *c = chan_get(chan);
    if (c == NULL) return;
    EnterCriticalSection(&c->cs);
    c->closed = 1;
    WakeAllConditionVariable(&c->not_empty);
    WakeAllConditionVariable(&c->not_full);
    LeaveCriticalSection(&c->cs);
}

size_t zrt_chan_len(uint64_t chan) {
    zrt_win_chan *c = chan_get(chan);
    if (c == NULL) return 0;
    EnterCriticalSection(&c->cs);
    size_t n = c->len;
    LeaveCriticalSection(&c->cs);
    return n;
}

size_t zrt_chan_capacity(uint64_t chan) {
    zrt_win_chan *c = chan_get(chan);
    if (c == NULL) return 0;
    return c->cap;
}

/* Returns 1 when `a` is ready, 2 when `b` is ready, 0 on timeout, error code < 0. */
int zrt_chan_select2(uint64_t a, uint64_t b) {
    zrt_win_chan *ca = chan_get(a);
    zrt_win_chan *cb = chan_get(b);
    if (ca == NULL || cb == NULL) return (int)ZRT_ERR_CHAN_INVALID;
    for (;;) {
        if (zrt_chan_len(a) > 0) return 1;
        if (zrt_chan_len(b) > 0) return 2;
        if (ca->closed) return 1;
        if (cb->closed) return 2;
        Sleep(1);
    }
}

/* Time helpers (§7). */
uint64_t zrt_now_ns(void) {
    LARGE_INTEGER f, c;
    QueryPerformanceFrequency(&f);
    QueryPerformanceCounter(&c);
    return (uint64_t)((double)c.QuadPart * 1e9 / (double)f.QuadPart);
}

void zrt_sleep_ns(uint64_t ns) {
    DWORD ms = (DWORD)(ns / 1000000ull);
    if (ms == 0 && ns > 0) ms = 1;
    Sleep(ms);
}

/* ------------------------------------------------------------------------- */
/* File I/O (RFC-0014): Win32 file API, same result codes as the POSIX side. */
/* ------------------------------------------------------------------------- */

#define ZRT_WIN_PATH_MAX 4096

static int win_path(zstr path, char *out, size_t cap) {
    if (path.ptr == NULL || path.len == 0 || path.len >= cap) return 0;
    memcpy(out, path.ptr, path.len);
    out[path.len] = 0;
    return 1;
}

int64_t zrt_file_read(zstr path, uint8_t *buf, size_t cap) {
    char p[ZRT_WIN_PATH_MAX];
    if (buf == NULL || !win_path(path, p, sizeof(p))) return ZRT_ERR_FILE_INVALID;
    HANDLE h = CreateFileA(p, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL,
                           OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (h == INVALID_HANDLE_VALUE) return ZRT_ERR_FILE_NOTFOUND;
    DWORD got = 0;
    int64_t total = 0;
    while (total < (int64_t)cap) {
        if (!ReadFile(h, buf + total, (DWORD)(cap - (size_t)total), &got, NULL)) {
            CloseHandle(h);
            return total > 0 ? total : ZRT_ERR_FILE_IO;
        }
        if (got == 0) break;
        total += (int64_t)got;
    }
    CloseHandle(h);
    return total;
}

int64_t zrt_file_write(zstr path, uint8_t *buf, size_t len) {
    char p[ZRT_WIN_PATH_MAX];
    if ((buf == NULL && len > 0) || !win_path(path, p, sizeof(p))) return ZRT_ERR_FILE_INVALID;
    HANDLE h = CreateFileA(p, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (h == INVALID_HANDLE_VALUE) return ZRT_ERR_FILE_IO;
    DWORD wrote = 0;
    size_t total = 0;
    while (total < len) {
        if (!WriteFile(h, buf + total, (DWORD)(len - total), &wrote, NULL)) {
            CloseHandle(h);
            return ZRT_ERR_FILE_IO;
        }
        total += wrote;
    }
    CloseHandle(h);
    return (int64_t)len;
}

int64_t zrt_file_size(zstr path) {
    char p[ZRT_WIN_PATH_MAX];
    if (!win_path(path, p, sizeof(p))) return ZRT_ERR_FILE_INVALID;
    WIN32_FILE_ATTRIBUTE_DATA fa;
    if (!GetFileAttributesExA(p, GetFileExInfoStandard, &fa)) return ZRT_ERR_FILE_NOTFOUND;
    if (fa.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) return ZRT_ERR_FILE_IO;
    LARGE_INTEGER sz;
    sz.HighPart = (LONG)fa.nFileSizeHigh;
    sz.LowPart = fa.nFileSizeLow;
    return (int64_t)sz.QuadPart;
}

int32_t zrt_file_exists(zstr path) {
    char p[ZRT_WIN_PATH_MAX];
    if (!win_path(path, p, sizeof(p))) return 0;
    DWORD at = GetFileAttributesA(p);
    return (at != INVALID_FILE_ATTRIBUTES) ? 1 : 0;
}

/* ------------------------------------------------------------------------- */
/* Environment, wall clock                                                  */
/* ------------------------------------------------------------------------- */

zstr zrt_env(zstr name) {
    char key[512];
    if (name.ptr == NULL || name.len == 0 || name.len >= sizeof(key)) {
        return zrt_str_make((uint8_t *)"", 0);
    }
    memcpy(key, name.ptr, name.len);
    key[name.len] = 0;
    char *v = getenv(key);
    if (v == NULL) return zrt_str_make((uint8_t *)"", 0);
    return zrt_str_make((uint8_t *)v, strlen(v));
}

uint64_t zrt_wall_clock_ns(void) {
    FILETIME ft;
    GetSystemTimeAsFileTime(&ft);
    ULARGE_INTEGER u;
    u.LowPart = ft.dwLowDateTime;
    u.HighPart = (DWORD)ft.dwHighDateTime;
    /* 100-ns intervals since 1601-01-01; shift to the UNIX epoch. */
    const uint64_t epoch_diff = 116444736000000000ull;
    if (u.QuadPart <= epoch_diff) return 0;
    return (u.QuadPart - epoch_diff) * 100ull;
}

/* ------------------------------------------------------------------------- */
/* TCP client (§7 / std.net): WinSock2.                                      */
/* ------------------------------------------------------------------------- */

#include <winsock2.h>
#include <ws2tcpip.h>

static int g_wsa_ready = 0;

static int win_wsa_init(void) {
    if (g_wsa_ready) return 1;
    WSADATA wsa;
    if (WSAStartup(MAKEWORD(2, 2), &wsa) != 0) return 0;
    g_wsa_ready = 1;
    return 1;
}

int64_t zrt_net_connect(zstr host, uint16_t port) {
    if (!win_wsa_init()) return ZRT_ERR_NET_IO;
    char h[512];
    if (host.ptr == NULL || host.len == 0 || host.len >= sizeof(h)) return ZRT_ERR_NET_INVALID;
    memcpy(h, host.ptr, host.len);
    h[host.len] = 0;
    char portbuf[16];
    snprintf(portbuf, sizeof(portbuf), "%u", (unsigned)port);
    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_protocol = IPPROTO_TCP;
    struct addrinfo *res = NULL;
    if (getaddrinfo(h, portbuf, &hints, &res) != 0) return ZRT_ERR_NET_RESOLVE;
    SOCKET s = INVALID_SOCKET;
    struct addrinfo *ai;
    for (ai = res; ai != NULL; ai = ai->ai_next) {
        s = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
        if (s == INVALID_SOCKET) continue;
        if (connect(s, ai->ai_addr, (int)ai->ai_addrlen) == 0) break;
        closesocket(s);
        s = INVALID_SOCKET;
    }
    freeaddrinfo(res);
    if (s == INVALID_SOCKET) return ZRT_ERR_NET_CONNECT;
    return (int64_t)s;
}

int64_t zrt_net_send(int64_t fd, uint8_t *buf, size_t len) {
    if (fd <= 0 || buf == NULL) return ZRT_ERR_NET_INVALID;
    SOCKET s = (SOCKET)fd;
    size_t sent = 0;
    while (sent < len) {
        int n = send(s, (const char *)(buf + sent), (int)(len - sent), 0);
        if (n <= 0) return ZRT_ERR_NET_IO;
        sent += (size_t)n;
    }
    return (int64_t)sent;
}

int64_t zrt_net_recv(int64_t fd, uint8_t *buf, size_t cap) {
    if (fd <= 0 || buf == NULL) return ZRT_ERR_NET_INVALID;
    if (cap == 0) return 0;
    int n = recv((SOCKET)fd, (char *)buf, (int)cap, 0);
    if (n < 0) return ZRT_ERR_NET_IO;
    return (int64_t)n;
}

int zrt_net_close(int64_t fd) {
    if (fd <= 0) return ZRT_ERR_NET_INVALID;
    if (closesocket((SOCKET)fd) != 0) return ZRT_ERR_NET_IO;
    return 0;
}

int zrt_net_set_timeout(int64_t fd, int32_t ms) {
    if (fd <= 0) return ZRT_ERR_NET_INVALID;
    DWORD t = (DWORD)(ms > 0 ? ms : 0);
    if (setsockopt((SOCKET)fd, SOL_SOCKET, SO_RCVTIMEO, (const char *)&t, sizeof(t)) != 0) {
        return ZRT_ERR_NET_IO;
    }
    if (setsockopt((SOCKET)fd, SOL_SOCKET, SO_SNDTIMEO, (const char *)&t, sizeof(t)) != 0) {
        return ZRT_ERR_NET_IO;
    }
    return 0;
}

/* Substring with clamped bounds (std.text uses this). */
zstr zrt_str_sub(zstr s, size_t start, size_t end) {
    if (s.ptr == NULL) return zrt_str_make((uint8_t *)"", 0);
    if (start > s.len) start = s.len;
    if (end > s.len) end = s.len;
    if (end < start) end = start;
    return zrt_str_make(s.ptr + start, end - start);
}

/* ------------------------------------------------------------------------- */
/* HTTP/1.1 + WebSocket server (M3-79). Kept in its own file for readability, */
/* but compiled as part of this translation unit: the Windows link path uses a */
/* single runtime object (COFF cannot merge several objects in one step).     */
/* ------------------------------------------------------------------------- */
#include "zrt_win_http.c"
