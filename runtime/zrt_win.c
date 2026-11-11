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
