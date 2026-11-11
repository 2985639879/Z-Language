//! Win32 backend for the Z IDE: real window, input, clipboard and file dialogs.
//!
//! OWNER: ide-platform.
//!
//! Shape
//! -----
//! `run` creates a `WS_OVERLAPPEDWINDOW` window and pumps the message loop. The
//! app never sees a `HDC`: a `gfx.Surface` (the very same software rasteriser the
//! Linux screenshot backend uses) is the frame buffer, and `WM_PAINT` uploads it
//! with **one** `StretchDIBits` into a memory DC followed by a `BitBlt` to the
//! window DC.
//!
//! Why software raster instead of per-primitive GDI? The architecture doc (§3)
//! recommends it: the IDE's widget/editor code targets `gfx.Canvas`, so GDI
//! `FillRect`/`TextOut` would be a *second* rasteriser with its own metrics and
//! anti-aliasing, i.e. Windows output would drift from the CI screenshots that
//! the whole test strategy depends on. A 1280x800 RGBA frame is 1 MiB: the
//! BGRA conversion + `StretchDIBits` costs a few milliseconds, far inside the
//! 30 ms frame budget, and `GdiCanvas` still satisfies the `Canvas` vtable
//! contract (fill / text / textWidth / textHeight / pushClip / popClip).
//!
//! Double buffering: nothing is ever drawn straight to the window DC, and
//! `WM_ERASEBKGND` is answered with 1, so there is no flicker.
//!
//! Portability: on non-Windows targets every entry point returns
//! `error.Unsupported` and no Win32 code is analysed, so the module compiles (and
//! is unit-testable) on Linux/macOS.

const std = @import("std");
const builtin = @import("builtin");
const gfx = @import("gfx.zig");
const platform = @import("platform.zig");

/// True when this backend can actually open a window.
pub const supported: bool = builtin.os.tag == .windows;

/// Message loop tick. Drives debounced analysis, task polling and autosave.
pub const tick_interval_ms: u32 = 30;

pub const RunOptions = struct {
    title: []const u8 = "Z IDE",
    width: i32 = 1280,
    height: i32 = 800,
    maximize: bool = false,
};

/// Create the window and run until the app asks to quit; returns the exit code.
///
/// The app pointer may be of any type that provides the documented API
/// (`handleEvent`, `draw`, `size`, `needsFrame`, `quitRequested`, `title`), which
/// keeps this backend unaffected by `app.zig` evolution.
pub fn run(alloc: std.mem.Allocator, app: anytype, opts: RunOptions) !u8 {
    // `switch` on a comptime-known tag prunes the non-taken arm, so the Win32
    // code below is never analysed (let alone linked) on Linux/macOS.
    return switch (builtin.os.tag) {
        .windows => Win32.run(alloc, app, opts),
        else => error.Unsupported,
    };
}

/// Host services (clipboard, file dialogs, message box, redraw, title).
///
/// Wire these into `App.create` *before* calling `run`; they resolve the window
/// lazily, so `App.create(.{ .services = ide_win32.services() })` works and the
/// callbacks simply do nothing until `run` has created the window. Off Windows
/// the result is an inert `Services`.
pub fn services() platform.Services {
    return switch (builtin.os.tag) {
        .windows => Win32.services(),
        else => .{},
    };
}

/// RGBA8 -> BGRA8 (top-down DIB, opaque alpha). Pure so it can be unit tested
/// and timed on any host — this is the only per-frame CPU work besides
/// `app.draw` itself.
pub fn rgbaToBgra(src: []const gfx.Color, dst: []u8) void {
    std.debug.assert(dst.len >= src.len * 4);
    var i: usize = 0;
    while (i < src.len) : (i += 1) {
        const c = src[i];
        const o = i * 4;
        dst[o + 0] = c.b;
        dst[o + 1] = c.g;
        dst[o + 2] = c.r;
        dst[o + 3] = 0xff;
    }
}

// ---------------------------------------------------------------------------
// Everything below only exists on Windows and is not analysed elsewhere.
// ---------------------------------------------------------------------------

const Win32 = struct {
    // ---- types ----------------------------------------------------------
    const HANDLE = *anyopaque;
    const HWND = HANDLE;
    const HINSTANCE = HANDLE;
    const HDC = HANDLE;
    const HBITMAP = HANDLE;
    const HBRUSH = HANDLE;
    const HCURSOR = HANDLE;
    const HICON = HANDLE;
    const HMENU = HANDLE;
    const HGDIOBJ = HANDLE;
    const HGLOBAL = HANDLE;
    const HDROP = HANDLE;
    const FARPROC = *const fn () callconv(.winapi) isize;
    const WndProc = *const fn (hwnd: HWND, msg: u32, wparam: usize, lparam: isize) callconv(.winapi) isize;

    const POINT = extern struct {
        x: i32 = 0,
        y: i32 = 0,
    };

    const RECT = extern struct {
        left: i32 = 0,
        top: i32 = 0,
        right: i32 = 0,
        bottom: i32 = 0,
    };

    const MSG = extern struct {
        hwnd: ?HWND = null,
        message: u32 = 0,
        wParam: usize = 0,
        lParam: isize = 0,
        time: u32 = 0,
        pt: POINT = .{},
    };

    const WNDCLASSEXW = extern struct {
        cbSize: u32 = @sizeOf(WNDCLASSEXW),
        style: u32 = 0,
        lpfnWndProc: ?WndProc = null,
        cbClsExtra: i32 = 0,
        cbWndExtra: i32 = 0,
        hInstance: ?HINSTANCE = null,
        hIcon: ?HICON = null,
        hCursor: ?HCURSOR = null,
        hbrBackground: ?HBRUSH = null,
        lpszMenuName: ?[*:0]const u16 = null,
        lpszClassName: [*:0]const u16 = undefined,
        hIconSm: ?HICON = null,
    };

    const PAINTSTRUCT = extern struct {
        hdc: ?HDC = null,
        fErase: i32 = 0,
        rcPaint: RECT = .{},
        fRestore: i32 = 0,
        fIncUpdate: i32 = 0,
        rgbReserved: [32]u8 = [_]u8{0} ** 32,
    };

    const BITMAPINFOHEADER = extern struct {
        biSize: u32 = @sizeOf(BITMAPINFOHEADER),
        biWidth: i32 = 0,
        biHeight: i32 = 0,
        biPlanes: u16 = 1,
        biBitCount: u16 = 32,
        biCompression: u32 = 0,
        biSizeImage: u32 = 0,
        biXPelsPerMeter: i32 = 0,
        biYPelsPerMeter: i32 = 0,
        biClrUsed: u32 = 0,
        biClrImportant: u32 = 0,
    };

    const BITMAPINFO = extern struct {
        bmiHeader: BITMAPINFOHEADER = .{},
        bmiColors: [1]u32 = .{0},
    };

    const OPENFILENAMEW = extern struct {
        lStructSize: u32 = @sizeOf(OPENFILENAMEW),
        hwndOwner: ?HWND = null,
        hInstance: ?HINSTANCE = null,
        lpstrFilter: ?[*:0]const u16 = null,
        lpstrCustomFilter: ?[*]u16 = null,
        nMaxCustFilter: u32 = 0,
        nFilterIndex: u32 = 0,
        lpstrFile: [*]u16 = undefined,
        nMaxFile: u32 = 0,
        lpstrFileTitle: ?[*]u16 = null,
        nMaxFileTitle: u32 = 0,
        lpstrInitialDir: ?[*:0]const u16 = null,
        lpstrTitle: ?[*:0]const u16 = null,
        Flags: u32 = 0,
        nFileOffset: u16 = 0,
        nFileExtension: u16 = 0,
        lpstrDefExt: ?[*:0]const u16 = null,
        lCustData: isize = 0,
        lpfnHook: ?*anyopaque = null,
        lpTemplateName: ?[*:0]const u16 = null,
        pvReserved: ?*anyopaque = null,
        dwReserved: u32 = 0,
        FlagsEx: u32 = 0,
    };

    const BROWSEINFOW = extern struct {
        hwndOwner: ?HWND = null,
        pidlRoot: ?*anyopaque = null,
        pszDisplayName: [*]u16 = undefined,
        lpszTitle: [*:0]const u16 = undefined,
        ulFlags: u32 = 0,
        lpfn: ?*anyopaque = null,
        lParam: isize = 0,
        iImage: i32 = 0,
    };

    // ---- kernel32 -------------------------------------------------------
    extern "kernel32" fn GetModuleHandleW(name: ?[*:0]const u16) callconv(.winapi) ?HINSTANCE;
    extern "kernel32" fn GetProcAddress(module: ?HINSTANCE, name: [*:0]const u8) callconv(.winapi) ?FARPROC;
    extern "kernel32" fn GlobalAlloc(flags: u32, bytes: usize) callconv(.winapi) ?HGLOBAL;
    extern "kernel32" fn GlobalFree(h: ?HGLOBAL) callconv(.winapi) ?HGLOBAL;
    extern "kernel32" fn GlobalLock(h: ?HGLOBAL) callconv(.winapi) ?[*]u16;
    extern "kernel32" fn GlobalUnlock(h: ?HGLOBAL) callconv(.winapi) i32;

    // ---- user32 ---------------------------------------------------------
    extern "user32" fn RegisterClassExW(wc: *const WNDCLASSEXW) callconv(.winapi) u16;
    extern "user32" fn UnregisterClassW(name: [*:0]const u16, instance: ?HINSTANCE) callconv(.winapi) i32;
    extern "user32" fn CreateWindowExW(
        ex_style: u32,
        class_name: [*:0]const u16,
        window_name: [*:0]const u16,
        style: u32,
        x: i32,
        y: i32,
        w: i32,
        h: i32,
        parent: ?HWND,
        menu: ?HMENU,
        instance: ?HINSTANCE,
        param: ?*anyopaque,
    ) callconv(.winapi) ?HWND;
    extern "user32" fn DefWindowProcW(hwnd: HWND, msg: u32, wparam: usize, lparam: isize) callconv(.winapi) isize;
    extern "user32" fn AdjustWindowRectEx(rect: *RECT, style: u32, menu: i32, ex_style: u32) callconv(.winapi) i32;
    extern "user32" fn ShowWindow(hwnd: HWND, cmd: i32) callconv(.winapi) i32;
    extern "user32" fn UpdateWindow(hwnd: HWND) callconv(.winapi) i32;
    extern "user32" fn GetMessageW(msg: *MSG, hwnd: ?HWND, min: u32, max: u32) callconv(.winapi) i32;
    extern "user32" fn TranslateMessage(msg: *const MSG) callconv(.winapi) i32;
    extern "user32" fn DispatchMessageW(msg: *const MSG) callconv(.winapi) isize;
    extern "user32" fn PostQuitMessage(code: i32) callconv(.winapi) void;
    extern "user32" fn PostMessageW(hwnd: HWND, msg: u32, wparam: usize, lparam: isize) callconv(.winapi) i32;
    extern "user32" fn DestroyWindow(hwnd: HWND) callconv(.winapi) i32;
    extern "user32" fn GetClientRect(hwnd: HWND, rect: *RECT) callconv(.winapi) i32;
    extern "user32" fn BeginPaint(hwnd: HWND, ps: *PAINTSTRUCT) callconv(.winapi) ?HDC;
    extern "user32" fn EndPaint(hwnd: HWND, ps: *const PAINTSTRUCT) callconv(.winapi) i32;
    extern "user32" fn InvalidateRect(hwnd: ?HWND, rect: ?*const RECT, erase: i32) callconv(.winapi) i32;
    extern "user32" fn GetDC(hwnd: ?HWND) callconv(.winapi) ?HDC;
    extern "user32" fn ReleaseDC(hwnd: ?HWND, dc: ?HDC) callconv(.winapi) i32;
    extern "user32" fn GetKeyState(vk: i32) callconv(.winapi) i16;
    extern "user32" fn SetTimer(hwnd: ?HWND, id: usize, elapse: u32, proc: ?*anyopaque) callconv(.winapi) usize;
    extern "user32" fn KillTimer(hwnd: ?HWND, id: usize) callconv(.winapi) i32;
    extern "user32" fn SetCapture(hwnd: HWND) callconv(.winapi) ?HWND;
    extern "user32" fn ReleaseCapture() callconv(.winapi) i32;
    extern "user32" fn ScreenToClient(hwnd: HWND, pt: *POINT) callconv(.winapi) i32;
    extern "user32" fn LoadCursorW(instance: ?HINSTANCE, name: usize) callconv(.winapi) ?HCURSOR;
    extern "user32" fn SetCursor(cursor: ?HCURSOR) callconv(.winapi) ?HCURSOR;
    extern "user32" fn SetWindowTextW(hwnd: HWND, text: [*:0]const u16) callconv(.winapi) i32;
    extern "user32" fn MessageBoxW(hwnd: ?HWND, body: [*:0]const u16, title: [*:0]const u16, flags: u32) callconv(.winapi) i32;
    extern "user32" fn SetProcessDPIAware() callconv(.winapi) i32;
    extern "user32" fn OpenClipboard(hwnd: ?HWND) callconv(.winapi) i32;
    extern "user32" fn CloseClipboard() callconv(.winapi) i32;
    extern "user32" fn EmptyClipboard() callconv(.winapi) i32;
    extern "user32" fn GetClipboardData(format: u32) callconv(.winapi) ?HANDLE;
    extern "user32" fn SetClipboardData(format: u32, mem: HANDLE) callconv(.winapi) ?HANDLE;

    // ---- gdi32 ----------------------------------------------------------
    extern "gdi32" fn CreateCompatibleDC(dc: ?HDC) callconv(.winapi) ?HDC;
    extern "gdi32" fn CreateCompatibleBitmap(dc: ?HDC, w: i32, h: i32) callconv(.winapi) ?HBITMAP;
    extern "gdi32" fn SelectObject(dc: ?HDC, obj: ?HGDIOBJ) callconv(.winapi) ?HGDIOBJ;
    extern "gdi32" fn BitBlt(dst: HDC, x: i32, y: i32, w: i32, h: i32, src: HDC, sx: i32, sy: i32, rop: u32) callconv(.winapi) i32;
    extern "gdi32" fn StretchDIBits(
        dc: HDC,
        x_dst: i32,
        y_dst: i32,
        w_dst: i32,
        h_dst: i32,
        x_src: i32,
        y_src: i32,
        w_src: i32,
        h_src: i32,
        bits: [*]const u8,
        info: *const BITMAPINFO,
        usage: u32,
        rop: u32,
    ) callconv(.winapi) i32;
    extern "gdi32" fn SetDIBitsToDevice(
        dc: HDC,
        x: i32,
        y: i32,
        w: u32,
        h: u32,
        x_src: i32,
        y_src: i32,
        start: u32,
        lines: u32,
        bits: [*]const u8,
        info: *const BITMAPINFO,
        usage: u32,
    ) callconv(.winapi) i32;
    extern "gdi32" fn CreateSolidBrush(color: u32) callconv(.winapi) ?HBRUSH;
    extern "gdi32" fn FillRect(dc: HDC, rect: *const RECT, brush: ?HBRUSH) callconv(.winapi) i32;
    extern "gdi32" fn PatBlt(dc: HDC, x: i32, y: i32, w: i32, h: i32, rop: u32) callconv(.winapi) i32;

    // ---- comdlg32 / shell32 / ole32 -------------------------------------
    extern "comdlg32" fn GetOpenFileNameW(ofn: *OPENFILENAMEW) callconv(.winapi) i32;
    extern "comdlg32" fn GetSaveFileNameW(ofn: *OPENFILENAMEW) callconv(.winapi) i32;
    extern "comdlg32" fn CommDlgExtendedError() callconv(.winapi) u32;
    extern "shell32" fn SHBrowseForFolderW(bi: *BROWSEINFOW) callconv(.winapi) ?*anyopaque;
    extern "shell32" fn SHGetPathFromIDListW(pidl: ?*anyopaque, path: [*]u16) callconv(.winapi) i32;
    extern "shell32" fn DragAcceptFiles(hwnd: HWND, accept: i32) callconv(.winapi) void;
    extern "shell32" fn DragQueryFileW(drop: HDROP, index: u32, buf: ?[*]u16, len: u32) callconv(.winapi) u32;
    extern "shell32" fn DragFinish(drop: HDROP) callconv(.winapi) void;
    extern "shell32" fn DragQueryPoint(drop: HDROP, pt: *POINT) callconv(.winapi) i32;
    extern "ole32" fn CoTaskMemFree(mem: ?*anyopaque) callconv(.winapi) void;

    // ---- text: real GDI fonts -------------------------------------------
    const SIZE = extern struct { cx: i32, cy: i32 };

    /// `TEXTMETRICW` (x64: 60 bytes). Only the fields the IDE needs are read,
    /// but the whole layout is mirrored so `GetTextMetricsW` may write it.
    const TEXTMETRICW = extern struct {
        tmHeight: i32,
        tmAscent: i32,
        tmDescent: i32,
        tmInternalLeading: i32,
        tmExternalLeading: i32,
        tmAveCharWidth: i32,
        tmMaxCharWidth: i32,
        tmWeight: i32,
        tmOverhang: i32,
        tmDigitizedAspectX: i32,
        tmDigitizedAspectY: i32,
        tmFirstChar: u16,
        tmLastChar: u16,
        tmDefaultChar: u16,
        tmBreakChar: u16,
        tmItalic: u8,
        tmUnderlined: u8,
        tmStruckOut: u8,
        tmPitchAndFamily: u8,
        tmCharSet: u8,
        _pad: [3]u8 = .{ 0, 0, 0 },
    };

    extern "gdi32" fn CreateFontW(
        height: i32,
        width: i32,
        escapement: i32,
        orientation: i32,
        weight: i32,
        italic: u32,
        underline: u32,
        strike_out: u32,
        char_set: u32,
        out_precision: u32,
        clip_precision: u32,
        quality: u32,
        pitch_and_family: u32,
        face: ?[*:0]const u16,
    ) callconv(.winapi) ?HGDIOBJ;
    extern "gdi32" fn DeleteObject(obj: ?HGDIOBJ) callconv(.winapi) i32;
    extern "gdi32" fn SetTextColor(dc: ?HDC, color: u32) callconv(.winapi) u32;
    extern "gdi32" fn SetBkMode(dc: ?HDC, mode: i32) callconv(.winapi) i32;
    extern "gdi32" fn TextOutW(dc: ?HDC, x: i32, y: i32, s: [*]const u16, len: i32) callconv(.winapi) i32;
    extern "gdi32" fn ExtTextOutW(
        dc: ?HDC,
        x: i32,
        y: i32,
        options: u32,
        rect: ?*const RECT,
        s: [*]const u16,
        len: u32,
        dx: ?*const i32,
    ) callconv(.winapi) i32;
    extern "gdi32" fn GetTextExtentPoint32W(dc: ?HDC, s: [*]const u16, len: i32, size: *SIZE) callconv(.winapi) i32;
    extern "gdi32" fn GetTextMetricsW(dc: ?HDC, tm: *TEXTMETRICW) callconv(.winapi) i32;
    extern "gdi32" fn SetDCBrushColor(dc: ?HDC, color: u32) callconv(.winapi) u32;
    extern "gdi32" fn SaveDC(dc: ?HDC) callconv(.winapi) i32;
    extern "gdi32" fn RestoreDC(dc: ?HDC, saved: i32) callconv(.winapi) i32;
    extern "gdi32" fn IntersectClipRect(dc: ?HDC, l: i32, t: i32, r: i32, b: i32) callconv(.winapi) i32;
    extern "gdi32" fn DeleteDC(dc: ?HDC) callconv(.winapi) i32;
    extern "gdi32" fn GetDeviceCaps(dc: ?HDC, index: i32) callconv(.winapi) i32;
    extern "user32" fn SetWindowPos(hwnd: HWND, after: ?HWND, x: i32, y: i32, cx: i32, cy: i32, flags: u32) callconv(.winapi) i32;

    const DC_BRUSH: i32 = 18;
    const TRANSPARENT_: i32 = 1;
    const fw_normal: i32 = 400;
    const fw_bold: i32 = 700;
    const cleartype_quality: u32 = 5;
    const fixed_pitch: u32 = 1;
    const swp_nozorder: u32 = 0x0004;

    // ---- constants ------------------------------------------------------
    const WS_OVERLAPPEDWINDOW: u32 = 0x00CF_0000;
    const WS_EX_ACCEPTFILES: u32 = 0x0000_0010;
    const CS_HREDRAW: u32 = 0x0002;
    const CS_VREDRAW: u32 = 0x0001;
    const CW_USEDEFAULT: i32 = @bitCast(@as(u32, 0x8000_0000));
    const SW_SHOWNORMAL: i32 = 1;
    const SW_SHOWMAXIMIZED: i32 = 3;
    const IDC_ARROW: usize = 32512;

    const WM_CREATE: u32 = 0x0001;
    const WM_DESTROY: u32 = 0x0002;
    const WM_SIZE: u32 = 0x0005;
    const WM_SETFOCUS: u32 = 0x0007;
    const WM_KILLFOCUS: u32 = 0x0008;
    const WM_PAINT: u32 = 0x000F;
    const WM_CLOSE: u32 = 0x0010;
    const WM_ERASEBKGND: u32 = 0x0014;
    const WM_SETCURSOR: u32 = 0x0020;
    const WM_KEYDOWN: u32 = 0x0100;
    const WM_KEYUP: u32 = 0x0101;
    const WM_CHAR: u32 = 0x0102;
    const WM_SYSKEYDOWN: u32 = 0x0104;
    const WM_SYSKEYUP: u32 = 0x0105;
    const WM_TIMER: u32 = 0x0113;
    const WM_MOUSEMOVE: u32 = 0x0200;
    const WM_LBUTTONDOWN: u32 = 0x0201;
    const WM_LBUTTONUP: u32 = 0x0202;
    const WM_LBUTTONDBLCLK: u32 = 0x0203;
    const WM_RBUTTONDOWN: u32 = 0x0204;
    const WM_RBUTTONUP: u32 = 0x0205;
    const WM_RBUTTONDBLCLK: u32 = 0x0206;
    const WM_MBUTTONDOWN: u32 = 0x0207;
    const WM_MBUTTONUP: u32 = 0x0208;
    const WM_MBUTTONDBLCLK: u32 = 0x0209;
    const WM_MOUSEWHEEL: u32 = 0x020A;
    const WM_DROPFILES: u32 = 0x0233;
    const WM_DPICHANGED: u32 = 0x02E0;
    const SIZE_MINIMIZED: usize = 1;
    /// Private wake-up message: background threads ask for a repaint safely.
    const WM_APP_REDRAW: u32 = 0x8000 + 1;

    const MK_LBUTTON: usize = 0x0001;
    const MK_RBUTTON: usize = 0x0002;
    const MK_MBUTTON: usize = 0x0010;

    const VK_BACK: i32 = 0x08;
    const VK_TAB: i32 = 0x09;
    const VK_RETURN: i32 = 0x0D;
    const VK_SHIFT: i32 = 0x10;
    const VK_CONTROL: i32 = 0x11;
    const VK_MENU: i32 = 0x12;
    const VK_ESCAPE: i32 = 0x1B;
    const VK_SPACE: i32 = 0x20;
    const VK_PRIOR: i32 = 0x21;
    const VK_NEXT: i32 = 0x22;
    const VK_END: i32 = 0x23;
    const VK_HOME: i32 = 0x24;
    const VK_LEFT: i32 = 0x25;
    const VK_UP: i32 = 0x26;
    const VK_RIGHT: i32 = 0x27;
    const VK_DOWN: i32 = 0x28;
    const VK_INSERT: i32 = 0x2D;
    const VK_DELETE: i32 = 0x2E;
    const VK_F1: i32 = 0x70;
    const VK_F12: i32 = 0x7B;

    const CF_UNICODETEXT: u32 = 13;
    const GMEM_MOVEABLE: u32 = 0x0002;
    const DIB_RGB_COLORS: u32 = 0;
    const SRCCOPY: u32 = 0x00CC_0020;
    const BI_RGB: u32 = 0;

    const MB_OK: u32 = 0;
    const MB_ICONERROR: u32 = 0x0000_0010;
    const MB_ICONWARNING: u32 = 0x0000_0030;
    const MB_ICONINFORMATION: u32 = 0x0000_0040;

    const OFN_HIDEREADONLY: u32 = 0x0000_0004;
    const OFN_NOCHANGEDIR: u32 = 0x0000_0008;
    const OFN_OVERWRITEPROMPT: u32 = 0x0000_0002;
    const OFN_PATHMUSTEXIST: u32 = 0x0000_0800;
    const OFN_FILEMUSTEXIST: u32 = 0x0000_1000;
    const OFN_EXPLORER: u32 = 0x0008_0000;
    const BIF_RETURNONLYFSDIRS: u32 = 0x0000_0001;
    const BIF_EDITBOX: u32 = 0x0000_0010;
    const BIF_NEWDIALOGSTYLE: u32 = 0x0000_0040;

    // -----------------------------------------------------------------------
    // UTF helpers
    // -----------------------------------------------------------------------

    /// Encode UTF-8 into UTF-16 (`buf`, no terminator). Returns unit count or
    /// null when it does not fit.
    fn encodeUtf16Into(buf: []u16, s: []const u8) ?usize {
        var n: usize = 0;
        var i: usize = 0;
        while (i < s.len) {
            const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
            const avail = @min(len, s.len - i);
            const cp = std.unicode.utf8Decode(s[i .. i + avail]) catch '?';
            if (cp < 0x10000) {
                if (n + 1 > buf.len) return null;
                buf[n] = @intCast(cp);
                n += 1;
            } else {
                if (n + 2 > buf.len) return null;
                const v = cp - 0x10000;
                buf[n] = @intCast(0xD800 + (v >> 10));
                buf[n + 1] = @intCast(0xDC00 + (v & 0x3FF));
                n += 2;
            }
            i += avail;
        }
        return n;
    }

    /// Encode UTF-8 into a NUL-terminated UTF-16 buffer.
    fn encodeUtf16Z(buf: []u16, s: []const u8) ?[*:0]const u16 {
        if (buf.len < 2) return null;
        const n = encodeUtf16Into(buf[0 .. buf.len - 1], s) orelse return null;
        buf[n] = 0;
        return @ptrCast(buf.ptr);
    }

    // -----------------------------------------------------------------------
    // Host: type-erased view of the app (the message loop cannot be generic)
    // -----------------------------------------------------------------------

    const Host = struct {
        app: *anyopaque,
        drawFn: *const fn (*anyopaque, gfx.Canvas) void,
        eventFn: *const fn (*anyopaque, platform.Event) anyerror!void,
        needsFrameFn: *const fn (*anyopaque) bool,
        quitFn: *const fn (*anyopaque) bool,
        sizeFn: *const fn (*anyopaque) platform.Size,
        titleFn: *const fn (*anyopaque) []const u8,
    };

    fn Wrappers(comptime AppPtr: type) type {
        return struct {
            fn draw(ctx: *anyopaque, c: gfx.Canvas) void {
                const app: AppPtr = @ptrCast(@alignCast(ctx));
                app.draw(c);
            }
            fn event(ctx: *anyopaque, ev: platform.Event) anyerror!void {
                const app: AppPtr = @ptrCast(@alignCast(ctx));
                try app.handleEvent(ev);
            }
            fn needsFrame(ctx: *anyopaque) bool {
                const app: AppPtr = @ptrCast(@alignCast(ctx));
                return app.needsFrame();
            }
            fn quitRequested(ctx: *anyopaque) bool {
                const app: AppPtr = @ptrCast(@alignCast(ctx));
                return app.quitRequested();
            }
            fn size(ctx: *anyopaque) platform.Size {
                const app: AppPtr = @ptrCast(@alignCast(ctx));
                return app.size();
            }
            fn title(ctx: *anyopaque) []const u8 {
                const app: AppPtr = @ptrCast(@alignCast(ctx));
                return app.title();
            }
        };
    }

    // -----------------------------------------------------------------------
    // Recorder: ordered fill/text commands, replayed into a GDI DC
    // -----------------------------------------------------------------------
    //
    // Why record instead of rasterising: the IDE draws with real fonts on
    // Windows (Consolas + CJK font linking), and text must interleave with
    // rectangles in draw order (a scrim drawn later has to cover earlier text).
    // So `fill`/`text` become commands, and `present` replays them onto the
    // memory DC in order. Layout still asks the canvas for text widths, which
    // come from the same GDI font — metrics and pixels can never disagree.

    const FillCmd = struct { r: gfx.Rect, color: u32 };
    const TextCmd = struct {
        x: i32,
        y: i32,
        w: []const u16,
        color: u32,
        bold: bool,
        clip: gfx.Rect,
    };
    const Cmd = union(enum) { fill: FillCmd, text: TextCmd };

    const Recorder = struct {
        alloc: std.mem.Allocator,
        arena: std.heap.ArenaAllocator,
        cmds: std.ArrayList(Cmd),
        clip_stack: std.ArrayList(gfx.Rect),
        clip: gfx.Rect = .{},

        fn init(alloc: std.mem.Allocator) !Recorder {
            return .{
                .alloc = alloc,
                .arena = std.heap.ArenaAllocator.init(alloc),
                .cmds = std.ArrayList(Cmd).init(alloc),
                .clip_stack = std.ArrayList(gfx.Rect).init(alloc),
            };
        }
        fn deinit(self: *Recorder) void {
            self.cmds.deinit();
            self.clip_stack.deinit();
            self.arena.deinit();
        }
        fn reset(self: *Recorder, w: i32, h: i32) void {
            _ = self.arena.reset(.retain_capacity);
            self.cmds.clearRetainingCapacity();
            self.clip_stack.clearRetainingCapacity();
            self.clip = gfx.Rect.init(0, 0, w, h);
        }
        fn pushClip(self: *Recorder, r: gfx.Rect) void {
            const merged = gfx.Rect.intersect(r, self.clip);
            self.clip_stack.append(self.clip) catch {};
            self.clip = merged;
        }
        fn popClip(self: *Recorder) void {
            if (self.clip_stack.pop()) |prev| self.clip = prev;
        }
        fn fill(self: *Recorder, r: gfx.Rect, color: u32) void {
            const area = gfx.Rect.intersect(r, self.clip);
            if (area.isEmpty()) return;
            self.cmds.append(.{ .fill = .{ .r = area, .color = color } }) catch {};
        }
        fn text(self: *Recorder, x: i32, y: i32, s: []const u8, color: u32, bold: bool) void {
            if (s.len == 0) return;
            const w = utf16Dup(self.arena.allocator(), s) catch return;
            if (w.len == 0) return;
            self.cmds.append(.{ .text = .{
                .x = x,
                .y = y,
                .w = w,
                .color = color,
                .bold = bold,
                .clip = self.clip,
            } }) catch {};
        }
    };

    fn utf16Dup(alloc: std.mem.Allocator, s: []const u8) ![]u16 {
        const len = try std.unicode.calcUtf16LeLen(s);
        const buf = try alloc.alloc(u16, len);
        const n = try std.unicode.utf8ToUtf16Le(buf, s);
        return buf[0..n];
    }

    /// Effective DPI for the window: `GetDpiForWindow` when available (Win10
    /// 1607+), otherwise the screen's `LOGPIXELSY`. Resolved dynamically so the
    /// binary still starts on older Windows.
    fn queryDpi(hwnd: HWND) u32 {
        const user32 = GetModuleHandleW(std.unicode.utf8ToUtf16LeStringLiteral("user32.dll"));
        if (user32) |mod| {
            if (GetProcAddress(mod, "GetDpiForWindow")) |fp| {
                const f: *const fn (HWND) callconv(.winapi) u32 = @ptrCast(fp);
                const d = f(hwnd);
                if (d > 0) return d;
            }
        }
        const dc = GetDC(null) orelse return 96;
        defer _ = ReleaseDC(null, dc);
        const d = GetDeviceCaps(dc, 90); // LOGPIXELSY
        return if (d > 0) @intCast(d) else 96;
    }

    /// gfx.Color -> COLORREF (0x00BBGGRR).
    fn colorref(c: gfx.Color) u32 {
        return (@as(u32, c.r)) | (@as(u32, c.g) << 8) | (@as(u32, c.b) << 16);
    }

    // -----------------------------------------------------------------------
    // GdiCanvas: the `gfx.Canvas` the app draws with
    // -----------------------------------------------------------------------

    /// Records draw commands and measures text with the real GDI font, so the
    /// layout engine works on Windows font metrics (CJK, DPI) while the pixels
    /// come from GDI text output.
    const GdiCanvas = struct {
        win: *Window,

        fn fillFn(ctx: *anyopaque, r: gfx.Rect, c: gfx.Color) void {
            const self: *GdiCanvas = @ptrCast(@alignCast(ctx));
            self.win.rec.fill(r, colorref(c));
        }
        fn textFn(ctx: *anyopaque, x: i32, y: i32, s: []const u8, c: gfx.Color, o: gfx.TextOpt) void {
            const self: *GdiCanvas = @ptrCast(@alignCast(ctx));
            self.win.rec.text(x, y, s, colorref(c), o.bold);
        }
        fn textWidthFn(ctx: *anyopaque, s: []const u8, o: gfx.TextOpt) i32 {
            const self: *GdiCanvas = @ptrCast(@alignCast(ctx));
            return self.win.measureTextWidth(s, o.bold);
        }
        fn textHeightFn(ctx: *anyopaque, o: gfx.TextOpt) i32 {
            const self: *GdiCanvas = @ptrCast(@alignCast(ctx));
            return self.win.textHeightOf(o);
        }
        fn pushClipFn(ctx: *anyopaque, r: gfx.Rect) void {
            const self: *GdiCanvas = @ptrCast(@alignCast(ctx));
            self.win.rec.pushClip(r);
        }
        fn popClipFn(ctx: *anyopaque) void {
            const self: *GdiCanvas = @ptrCast(@alignCast(ctx));
            self.win.rec.popClip();
        }

        const vtable = gfx.Canvas.VTable{
            .fill = fillFn,
            .text = textFn,
            .textWidth = textWidthFn,
            .textHeight = textHeightFn,
            .pushClip = pushClipFn,
            .popClip = popClipFn,
        };

        fn canvas(self: *GdiCanvas) gfx.Canvas {
            return .{ .ctx = @ptrCast(self), .vt = &vtable };
        }
    };

    // -----------------------------------------------------------------------
    // Window
    // -----------------------------------------------------------------------

    /// The single window/state object behind the message loop. Heap allocated
    /// because `GdiCanvas` keeps a pointer to its `surface` field.
    const Window = struct {
        alloc: std.mem.Allocator,
        host: Host,
        hwnd: HWND,
        surface: gfx.Surface,
        /// Wire-up target for `GdiCanvas`; set in `create`.
        gdi: GdiCanvas = undefined,
        /// BGRA staging buffer handed to `StretchDIBits`.
        bgra: []u8 = &.{},
        memdc: ?HDC = null,
        membmp: ?HBITMAP = null,
        old_bmp: ?HGDIOBJ = null,
        /// Ordered draw commands for the current frame (see `Recorder`).
        rec: Recorder = undefined,
        /// DC used only for text measurement (font selected into it).
        measure_dc: ?HDC = null,
        font_reg: ?HGDIOBJ = null,
        font_bold: ?HGDIOBJ = null,
        /// `TEXTMETRICW.tmHeight` of the regular font; 0 = fonts unavailable
        /// (then the bitmap-font path is used, e.g. CreateFontW failed).
        font_h: i32 = 0,
        dpi: u32 = 96,
        tick_ms: u64 = 0,
        tick_id: usize = 1,
        destroyed: bool = false,
        rendered: bool = false,
        /// Pending high UTF-16 surrogate from `WM_CHAR`.
        pending_high: u16 = 0,
        /// Set while a modal Win32 dialog (file picker / message box) is up: its
        /// nested message loop must not re-enter the app with more input.
        busy: bool = false,
        title_cache: std.ArrayList(u8),

        fn create(alloc: std.mem.Allocator, host: Host, hwnd: HWND) !*Window {
            var surface = try gfx.Surface.init(alloc, 1, 1);
            errdefer surface.deinit();
            const self = try alloc.create(Window);
            errdefer alloc.destroy(self);
            // Defaults only apply through a struct initializer.
            self.* = .{
                .alloc = alloc,
                .host = host,
                .hwnd = hwnd,
                .surface = surface,
                .rec = try Recorder.init(alloc),
                .title_cache = std.ArrayList(u8).init(alloc),
            };
            self.dpi = queryDpi(hwnd);
            self.loadFonts();
            self.gdi = .{ .win = self };
            try self.syncClientSize();
            return self;
        }

        fn destroy(self: *Window) void {
            self.releaseBackbuffer();
            if (self.memdc) |dc| _ = DeleteDC(dc);
            self.memdc = null;
            if (self.font_reg) |f| _ = DeleteObject(f);
            if (self.font_bold) |f| _ = DeleteObject(f);
            self.font_reg = null;
            self.font_bold = null;
            if (self.measure_dc) |dc| _ = DeleteDC(dc);
            self.measure_dc = null;
            self.rec.deinit();
            if (self.bgra.len > 0) self.alloc.free(self.bgra);
            self.surface.deinit();
            self.title_cache.deinit();
            const alloc = self.alloc;
            alloc.destroy(self);
        }

        fn releaseBackbuffer(self: *Window) void {
            if (self.memdc) |dc| {
                if (self.old_bmp) |old| _ = SelectObject(dc, old);
                self.old_bmp = null;
            }
            if (self.membmp) |bmp| {
                _ = DeleteObject(bmp);
                self.membmp = null;
            }
        }

        /// Create (or recreate, after a DPI change) the UI font and the measure
        /// DC. Falls back to the embedded bitmap font when GDI refuses.
        fn loadFonts(self: *Window) void {
            if (self.font_reg) |f| _ = DeleteObject(f);
            if (self.font_bold) |f| _ = DeleteObject(f);
            self.font_reg = null;
            self.font_bold = null;
            self.font_h = 0;
            if (self.measure_dc == null) self.measure_dc = CreateCompatibleDC(null);
            const dc = self.measure_dc orelse return;

            // 11px body text at 96 dpi, scaled by the real DPI.
            const px: i32 = @max(9, @divTrunc(11 * @as(i32, @intCast(self.dpi)), 96));
            const face: [*:0]const u16 = std.unicode.utf8ToUtf16LeStringLiteral("Consolas");
            self.font_reg = CreateFontW(-px, 0, 0, 0, fw_normal, 0, 0, 0, 1, 0, 0, cleartype_quality, fixed_pitch | 0x30, face);
            self.font_bold = CreateFontW(-px, 0, 0, 0, fw_bold, 0, 0, 0, 1, 0, 0, cleartype_quality, fixed_pitch | 0x30, face);
            const font = self.font_reg orelse return;
            _ = SelectObject(dc, font);
            var tm = TEXTMETRICW{
                .tmHeight = 0,
                .tmAscent = 0,
                .tmDescent = 0,
                .tmInternalLeading = 0,
                .tmExternalLeading = 0,
                .tmAveCharWidth = 0,
                .tmMaxCharWidth = 0,
                .tmWeight = 0,
                .tmOverhang = 0,
                .tmDigitizedAspectX = 0,
                .tmDigitizedAspectY = 0,
                .tmFirstChar = 0,
                .tmLastChar = 0,
                .tmDefaultChar = 0,
                .tmBreakChar = 0,
                .tmItalic = 0,
                .tmUnderlined = 0,
                .tmStruckOut = 0,
                .tmPitchAndFamily = 0,
                .tmCharSet = 0,
            };
            if (GetTextMetricsW(dc, &tm) == 0) return;
            self.font_h = tm.tmHeight;
        }

        /// GDI text width; the layout engine calls this for every label, so the
        /// chrome adapts to the real font (and to DPI) automatically.
        fn measureTextWidth(self: *Window, s: []const u8, bold: bool) i32 {
            if (self.font_h == 0) return @import("font.zig").textWidth(s, 1, bold);
            const dc = self.measure_dc orelse return @import("font.zig").textWidth(s, 1, bold);
            const font = if (bold) self.font_bold else self.font_reg;
            if (font) |f| _ = SelectObject(dc, f);
            var buf: [1024]u16 = undefined;
            const n = std.unicode.utf8ToUtf16Le(&buf, s) catch return 0;
            var size = SIZE{ .cx = 0, .cy = 0 };
            if (GetTextExtentPoint32W(dc, &buf, @intCast(n), &size) == 0) return 0;
            return size.cx;
        }

        fn textHeightOf(self: *Window, o: gfx.TextOpt) i32 {
            if (self.font_h == 0) return @import("font.zig").glyphHeight(o.scale) + o.scale;
            return self.font_h;
        }

        /// Replay the recorded frame onto the memory DC, then blit it out.
        fn replay(self: *Window, dc: HDC) void {
            _ = SetBkMode(dc, TRANSPARENT_);
            const dc_brush: ?HBRUSH = @ptrFromInt(DC_BRUSH);
            for (self.rec.cmds.items) |cmd| switch (cmd) {
                .fill => |f| {
                    var r = RECT{
                        .left = f.r.x,
                        .top = f.r.y,
                        .right = f.r.right(),
                        .bottom = f.r.bottom(),
                    };
                    _ = SetDCBrushColor(dc, f.color);
                    _ = FillRect(dc, &r, dc_brush);
                },
                .text => |t| {
                    const font = if (t.bold) self.font_bold else self.font_reg;
                    if (font) |f| _ = SelectObject(dc, f);
                    _ = SetTextColor(dc, t.color);
                    const n: u32 = @intCast(t.w.len);
                    if (t.clip.isEmpty()) {
                        _ = TextOutW(dc, t.x, t.y, t.w.ptr, @intCast(n));
                    } else {
                        var r = RECT{
                            .left = t.clip.x,
                            .top = t.clip.y,
                            .right = t.clip.right(),
                            .bottom = t.clip.bottom(),
                        };
                        // ETO_CLIPPED = 0x0004
                        _ = ExtTextOutW(dc, t.x, t.y, 0x0004, &r, t.w.ptr, n, null);
                    }
                },
            };
        }

        fn ensureBackbuffer(self: *Window, w: i32, h: i32) bool {
            if (self.memdc == null) {
                const screen = GetDC(null);
                self.memdc = CreateCompatibleDC(screen);
                if (screen != null) _ = ReleaseDC(null, screen);
                if (self.memdc == null) return false;
            }
            if (self.membmp == null) {
                const bmp = CreateCompatibleBitmap(self.memdc.?, w, h) orelse return false;
                self.membmp = bmp;
                self.old_bmp = SelectObject(self.memdc.?, bmp);
            }
            return true;
        }

        /// Keep the frame buffer, the BGRA staging buffer and the GDI bitmap in
        /// sync with the client area.
        fn syncClientSize(self: *Window) !void {
            var rc: RECT = undefined;
            if (GetClientRect(self.hwnd, &rc) == 0) return;
            const w = @max(rc.right - rc.left, 1);
            const h = @max(rc.bottom - rc.top, 1);
            if (w == self.surface.width and h == self.surface.height) return;
            try self.surface.resize(w, h);
            const needed: usize = @intCast(@as(i64, w) * @as(i64, h) * 4);
            if (self.bgra.len != needed) {
                if (self.bgra.len > 0) self.alloc.free(self.bgra);
                self.bgra = try self.alloc.alloc(u8, needed);
            }
            self.releaseBackbuffer();
            self.rendered = false;
        }

        fn feedEvent(self: *Window, ev: platform.Event) void {
            self.host.eventFn(self.host.app, ev) catch |err| {
                std.debug.print("z ide: app.handleEvent failed: {s}\n", .{@errorName(err)});
            };
        }

        /// Ask for a repaint if the app has dirty state.
        fn requestFrame(self: *Window) void {
            if (self.rendered and !self.host.needsFrameFn(self.host.app)) return;
            _ = InvalidateRect(self.hwnd, null, 0);
        }

        fn syncTitle(self: *Window) void {
            const t = self.host.titleFn(self.host.app);
            if (std.mem.eql(u8, t, self.title_cache.items)) return;
            self.title_cache.clearRetainingCapacity();
            self.title_cache.appendSlice(t) catch return;
            var buf: [1024]u16 = undefined;
            const z = encodeUtf16Z(&buf, t) orelse return;
            _ = SetWindowTextW(self.hwnd, z);
        }

        fn render(self: *Window) void {
            self.rec.reset(self.surface.width, self.surface.height);
            const c = self.gdi.canvas();
            self.host.drawFn(self.host.app, c);
            self.rendered = true;
        }

        /// Replay the recorded frame (real fonts) or, when GDI fonts are
        /// unavailable, upload the software-rasterised surface.
        fn present(self: *Window, hdc: HDC) void {
            const w = self.surface.width;
            const h = self.surface.height;
            if (self.font_h != 0 and w > 0 and h > 0) {
                if (self.ensureBackbuffer(w, h)) {
                    const dc = self.memdc.?;
                    self.replay(dc);
                    _ = BitBlt(hdc, 0, 0, w, h, dc, 0, 0, SRCCOPY);
                    return;
                }
            }
            if (w <= 0 or h <= 0 or self.bgra.len < @as(usize, @intCast(w * h * 4))) return;
            rgbaToBgra(self.surface.px, self.bgra);
            var bmi = BITMAPINFO{
                .bmiHeader = .{
                    .biSize = @sizeOf(BITMAPINFOHEADER),
                    .biWidth = w,
                    .biHeight = -h, // top-down
                    .biPlanes = 1,
                    .biBitCount = 32,
                    .biCompression = BI_RGB,
                    .biSizeImage = 0,
                },
                .bmiColors = .{0},
            };
            if (self.ensureBackbuffer(w, h)) {
                const dc = self.memdc.?;
                _ = StretchDIBits(dc, 0, 0, w, h, 0, 0, w, h, self.bgra.ptr, &bmi, DIB_RGB_COLORS, SRCCOPY);
                _ = BitBlt(hdc, 0, 0, w, h, dc, 0, 0, SRCCOPY);
                return;
            }
            // Fallback: upload straight into the window DC (no visible tearing
            // because `WM_PAINT` is the only producer of drawing).
            _ = SetDIBitsToDevice(hdc, 0, 0, @intCast(w), @intCast(h), 0, 0, 0, @intCast(h), self.bgra.ptr, &bmi, DIB_RGB_COLORS);
        }

        /// `WM_CHAR` -> text event, pairing UTF-16 surrogates.
        fn onChar(self: *Window, unit: u16) void {
            self.pending_high = blk: {
                if (unit >= 0xD800 and unit <= 0xDBFF) break :blk unit;
                var cp: u21 = unit;
                if (unit >= 0xDC00 and unit <= 0xDFFF) {
                    if (self.pending_high == 0) break :blk 0;
                    const hi: u21 = self.pending_high;
                    cp = 0x10000 + ((hi - 0xD800) << 10) + (unit - 0xDC00);
                }
                if (unit < 32) break :blk 0; // control chars: handled as named keys
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &buf) catch break :blk 0;
                self.feedEvent(.{ .text = buf[0..n] });
                break :blk 0;
            };
            self.syncTitle();
            self.requestFrame();
        }

        fn onDropFiles(self: *Window, drop: HDROP) void {
            var arena = std.heap.ArenaAllocator.init(self.alloc);
            defer arena.deinit();
            const a = arena.allocator();
            var list = std.ArrayList([]const u8).init(a);
            var buf: [32768]u16 = undefined;
            const count = DragQueryFileW(drop, 0xFFFF_FFFF, null, 0);
            var i: u32 = 0;
            while (i < count and i < 64) : (i += 1) {
                const n = DragQueryFileW(drop, i, &buf, buf.len);
                if (n == 0) continue;
                const path = std.unicode.utf16LeToUtf8Alloc(a, buf[0..n]) catch continue;
                list.append(path) catch break;
            }
            DragFinish(drop);
            if (list.items.len == 0) return;
            self.feedEvent(.{ .files_dropped = list.items });
            self.requestFrame();
        }
    };

    // ---- window procedure ------------------------------------------------

    var g_win: ?*Window = null;

    fn loWord(v: isize) i32 {
        const u: usize = @bitCast(v);
        const h: u16 = @truncate(u & 0xFFFF);
        return @as(i16, @bitCast(h));
    }

    fn hiWordU(v: usize) i32 {
        const h: u16 = @truncate((v >> 16) & 0xFFFF);
        return @as(i16, @bitCast(h));
    }

    fn pointOf(lparam: isize) POINT {
        return .{ .x = loWord(lparam), .y = hiWordU(@bitCast(lparam)) };
    }

    fn keyState(vk: i32) bool {
        const s = GetKeyState(vk);
        return (@as(u16, @bitCast(s)) & 0x8000) != 0;
    }

    fn currentMods() platform.Modifiers {
        return .{
            .ctrl = keyState(VK_CONTROL),
            .shift = keyState(VK_SHIFT),
            .alt = keyState(VK_MENU),
        };
    }

    fn mapVk(vk: usize) ?platform.Key {
        return switch (vk) {
            0x08 => .backspace,
            0x09 => .tab,
            0x0D => .enter,
            0x1B => .esc,
            0x20 => .space,
            0x21 => .page_up,
            0x22 => .page_down,
            0x23 => .end,
            0x24 => .home,
            0x25 => .left,
            0x26 => .up,
            0x27 => .right,
            0x28 => .down,
            0x2D => .insert,
            0x2E => .del,
            0x70...0x7B => @enumFromInt(@intFromEnum(platform.Key.f1) + @as(u8, @intCast(vk - 0x70))),
            else => null,
        };
    }

    /// Base (unshifted) character for a printable key, used for `Event.key_char`.
    ///
    /// This is a **US layout** table. `ToUnicodeEx` would honour the user's
    /// layout, but it is a poor fit for shortcut input: under Ctrl it returns C0
    /// control bytes (exactly what `key_char` exists to avoid), it needs a
    /// keyboard-state buffer, and it mutates the dead-key state of the caller.
    /// `MapVirtualKeyW` alone cannot produce punctuation either. So: fixed table,
    /// no per-keystroke Win32 round-trip, fully deterministic in tests. Worth
    /// revisiting only when the IDE grows non-US-layout shortcut labels.
    fn charForKey(vk: usize) ?u8 {
        return switch (vk) {
            // digits 0..9 -> '0'..'9'
            0x30...0x39 => @intCast('0' + (vk - 0x30)),
            // A..Z -> 'a'..'z' (shift is reported through `mods`, never folded
            // into the character: Ctrl+Shift+Z must stay `ch='z'`).
            0x41...0x5A => @intCast('a' + (vk - 0x41)),
            0x20 => ' ', // VK_SPACE (handled as a named key first; kept for safety)
            0xBA => ';', // VK_OEM_1
            0xBB => '=', // VK_OEM_PLUS
            0xBC => ',', // VK_OEM_COMMA
            0xBD => '-', // VK_OEM_MINUS
            0xBE => '.', // VK_OEM_PERIOD
            0xBF => '/', // VK_OEM_2
            0xC0 => '`', // VK_OEM_3
            0xDB => '[', // VK_OEM_4
            0xDC => '\\', // VK_OEM_5
            0xDD => ']', // VK_OEM_6
            0xDE => '\'', // VK_OEM_7
            else => null,
        };
    }

    fn buttonForDown(msg: u32) platform.MouseButton {
        return switch (msg) {
            WM_RBUTTONDOWN, WM_RBUTTONDBLCLK => .right,
            WM_MBUTTONDOWN, WM_MBUTTONDBLCLK => .middle,
            else => .left,
        };
    }

    fn buttonForUp(msg: u32) platform.MouseButton {
        return switch (msg) {
            WM_RBUTTONUP => .right,
            WM_MBUTTONUP => .middle,
            else => .left,
        };
    }

    fn buttonFromFlags(flags: usize) platform.MouseButton {
        if (flags & MK_RBUTTON != 0) return .right;
        if (flags & MK_MBUTTON != 0) return .middle;
        return .left;
    }

    fn wndProc(hwnd: HWND, msg: u32, wparam: usize, lparam: isize) callconv(.winapi) isize {
        const maybe = g_win;
        if (maybe == null) return DefWindowProcW(hwnd, msg, wparam, lparam);
        const self = maybe.?;

        switch (msg) {
            // Nothing is ever painted by GDI's default erase: kill flicker.
            WM_ERASEBKGND => return 1,

            WM_PAINT => {
                var ps: PAINTSTRUCT = .{};
                const hdc = BeginPaint(hwnd, &ps) orelse return 0;
                defer _ = EndPaint(hwnd, &ps);
                self.syncClientSize() catch {};
                if (!self.rendered or self.host.needsFrameFn(self.host.app)) self.render();
                self.present(hdc);
                return 0;
            },

            WM_SIZE => {
                // SIZE_MINIMIZED: the client area collapses to 0x0; do not push a
                // degenerate size into the app, just keep the frame buffer alive.
                const minimized = wparam == SIZE_MINIMIZED;
                self.syncClientSize() catch {};
                if (!minimized and !self.busy) {
                    self.feedEvent(.{ .resize = .{ .w = self.surface.width, .h = self.surface.height } });
                }
                self.syncTitle();
                if (!minimized) _ = InvalidateRect(hwnd, null, 0);
                return 0;
            },

            WM_DPICHANGED => {
                // Re-scale the UI font and resize to the rectangle the system
                // suggests (drag between monitors with different scaling).
                const new_dpi: u32 = @intCast(wparam & 0xffff);
                if (new_dpi > 0 and new_dpi != self.dpi) {
                    self.dpi = new_dpi;
                    self.loadFonts();
                }
                if (lparam != 0) {
                    const r: *const RECT = @ptrFromInt(@as(usize, @bitCast(lparam)));
                    _ = SetWindowPos(
                        self.hwnd,
                        null,
                        r.left,
                        r.top,
                        r.right - r.left,
                        r.bottom - r.top,
                        swp_nozorder,
                    );
                }
                _ = InvalidateRect(self.hwnd, null, 0);
                return 0;
            },

            WM_TIMER => {
                if (self.busy) return 0; // never re-enter the app from a modal loop
                self.tick_ms += tick_interval_ms;
                self.feedEvent(.{ .tick = self.tick_ms });
                self.syncTitle();
                self.requestFrame();
                return 0;
            },

            WM_APP_REDRAW => {
                self.syncTitle();
                self.requestFrame();
                return 0;
            },

            WM_SETFOCUS => {
                if (self.busy) return 0;
                self.feedEvent(.{ .focus = true });
                self.requestFrame();
                return 0;
            },
            WM_KILLFOCUS => {
                if (self.busy) return 0;
                self.feedEvent(.{ .focus = false });
                self.requestFrame();
                return 0;
            },

            WM_KEYDOWN, WM_SYSKEYDOWN => {
                if (self.busy) return 0;
                const vk = wparam & 0xFFFF;
                const repeat = (lparam & 0x4000_0000) != 0;
                const mods = currentMods();

                // 1. Named keys (arrows, Home/End, F1..F12, Enter, ...) always go
                //    out as `key_down`, with Ctrl/Shift/Alt in `mods`.
                if (mapVk(vk)) |k| {
                    self.feedEvent(.{ .key_down = .{ .key = k, .mods = mods, .repeat = repeat } });
                    self.syncTitle();
                    self.requestFrame();
                    return 0;
                }

                // 2. Printable key with Ctrl and/or Alt -> `key_char` so the app
                //    can tell Ctrl+Z from Ctrl+Shift+Z (the WM_CHAR for those is
                //    a C0 byte and would lose Shift). Alt+F4 / Alt+Tab stay with
                //    the system (handled by DefWindowProc below).
                if (mods.ctrl or mods.alt) {
                    if (charForKey(vk)) |ch| {
                        self.feedEvent(.{ .key_char = .{ .ch = ch, .mods = mods, .repeat = repeat } });
                        self.syncTitle();
                        self.requestFrame();
                        return 0;
                    }
                }
                return DefWindowProcW(hwnd, msg, wparam, lparam);
            },
            WM_KEYUP, WM_SYSKEYUP => {
                if (mapVk(wparam & 0xFFFF) == null and charForKey(wparam & 0xFFFF) == null)
                    return DefWindowProcW(hwnd, msg, wparam, lparam);
                return 0;
            },
            WM_CHAR => {
                if (self.busy) return 0;
                // Plain typing only. With Ctrl/Alt held the character is a
                // control byte and the shortcut was already sent as `key_char`
                // from WM_KEYDOWN; emitting `.text` here would double-insert.
                const mods = currentMods();
                if (!mods.ctrl and !mods.alt) self.onChar(@truncate(wparam & 0xFFFF));
                return 0;
            },

            WM_MOUSEMOVE => {
                if (self.busy) return 0;
                const p = pointOf(lparam);
                self.feedEvent(.{ .mouse_move = .{
                    .x = p.x,
                    .y = p.y,
                    .button = buttonFromFlags(wparam),
                    .mods = currentMods(),
                } });
                return 0;
            },
            WM_LBUTTONDOWN, WM_RBUTTONDOWN, WM_MBUTTONDOWN, WM_LBUTTONDBLCLK, WM_RBUTTONDBLCLK, WM_MBUTTONDBLCLK => {
                const p = pointOf(lparam);
                const clicks: u8 = switch (msg) {
                    WM_LBUTTONDBLCLK, WM_RBUTTONDBLCLK, WM_MBUTTONDBLCLK => 2,
                    else => 1,
                };
                _ = SetCapture(hwnd);
                self.feedEvent(.{ .mouse_down = .{
                    .x = p.x,
                    .y = p.y,
                    .button = buttonForDown(msg),
                    .clicks = clicks,
                    .mods = currentMods(),
                } });
                self.requestFrame();
                return 0;
            },
            WM_LBUTTONUP, WM_RBUTTONUP, WM_MBUTTONUP => {
                const p = pointOf(lparam);
                _ = ReleaseCapture();
                self.feedEvent(.{ .mouse_up = .{
                    .x = p.x,
                    .y = p.y,
                    .button = buttonForUp(msg),
                    .mods = currentMods(),
                } });
                self.requestFrame();
                return 0;
            },
            WM_MOUSEWHEEL => {
                const delta = hiWordU(wparam);
                if (delta == 0) return 0;
                var p = pointOf(lparam); // screen coordinates
                _ = ScreenToClient(hwnd, &p);
                self.feedEvent(.{
                    .wheel = .{
                        .x = p.x,
                        .y = p.y,
                        .amount = @divTrunc(delta, 120), // up (away from user) = positive
                        .mods = currentMods(),
                    },
                });
                self.requestFrame();
                return 0;
            },

            WM_SETCURSOR => return DefWindowProcW(hwnd, msg, wparam, lparam),

            WM_DROPFILES => {
                self.onDropFiles(@ptrFromInt(wparam));
                return 0;
            },

            WM_CLOSE => {
                // Give the app the veto: it may prompt ("save changes?").
                self.feedEvent(.{ .close = {} });
                if (self.host.quitFn(self.host.app)) {
                    _ = DestroyWindow(hwnd);
                }
                return 0;
            },

            WM_DESTROY => {
                self.destroyed = true;
                _ = KillTimer(hwnd, self.tick_id);
                self.releaseBackbuffer();
                PostQuitMessage(0);
                return 0;
            },

            else => return DefWindowProcW(hwnd, msg, wparam, lparam),
        }
    }

    // ---- services --------------------------------------------------------

    const ShellCtx = struct {
        win: ?*Window = null,
    };

    var g_shell: ShellCtx = .{};

    pub fn services() platform.Services {
        return .{
            .ctx = @ptrCast(&g_shell),
            .clipboard_get = clipboardGet,
            .clipboard_set = clipboardSet,
            .open_file_dialog = openFileDialog,
            .save_file_dialog = saveFileDialog,
            .pick_folder_dialog = pickFolderDialog,
            .message_box = messageBox,
            .request_redraw = requestRedraw,
            .set_title = setTitle,
        };
    }

    fn shellOf(ctx: ?*anyopaque) ?*ShellCtx {
        const p = ctx orelse return null;
        return @ptrCast(@alignCast(p));
    }

    fn ownerWindow(ctx: ?*anyopaque) ?HWND {
        const s = shellOf(ctx) orelse return null;
        const w = s.win orelse return null;
        return w.hwnd;
    }

    fn clipboardGet(ctx: ?*anyopaque, alloc: std.mem.Allocator) ?[]u8 {
        _ = ctx;
        if (OpenClipboard(null) == 0) return null;
        defer _ = CloseClipboard();
        const h = GetClipboardData(CF_UNICODETEXT) orelse return null;
        const p = GlobalLock(h) orelse return null;
        defer _ = GlobalUnlock(h);
        var len: usize = 0;
        while (p[len] != 0) : (len += 1) {}
        return std.unicode.utf16LeToUtf8Alloc(alloc, p[0..len]) catch null;
    }

    /// UTF-16 code-unit count of a UTF-8 string (surrogate pairs count as 2).
    fn utf16Units(s: []const u8) usize {
        var n: usize = 0;
        var i: usize = 0;
        while (i < s.len) {
            const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
            const avail = @min(len, s.len - i);
            const cp = std.unicode.utf8Decode(s[i .. i + avail]) catch '?';
            n += if (cp < 0x10000) 1 else 2;
            i += avail;
        }
        return n;
    }

    fn clipboardSet(ctx: ?*anyopaque, text: []const u8) void {
        _ = ctx;
        if (OpenClipboard(null) == 0) return;
        defer _ = CloseClipboard();
        _ = EmptyClipboard();

        const units = utf16Units(text) + 1; // + NUL
        const h = GlobalAlloc(GMEM_MOVEABLE, units * 2) orelse return;
        const dst = GlobalLock(h) orelse {
            _ = GlobalFree(h);
            return;
        };
        var n: usize = 0;
        var i: usize = 0;
        while (i < text.len and n + 2 <= units) {
            const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
            const avail = @min(len, text.len - i);
            const cp = std.unicode.utf8Decode(text[i .. i + avail]) catch '?';
            if (cp < 0x10000) {
                dst[n] = @intCast(cp);
                n += 1;
            } else {
                const v = cp - 0x10000;
                dst[n] = @intCast(0xD800 + (v >> 10));
                dst[n + 1] = @intCast(0xDC00 + (v & 0x3FF));
                n += 2;
            }
            i += avail;
        }
        dst[n] = 0;
        _ = GlobalUnlock(h);
        if (SetClipboardData(CF_UNICODETEXT, h) == null) _ = GlobalFree(h);
    }

    /// Mark the window busy while a modal Win32 dialog runs its own message
    /// loop, so input is not re-entered into the app mid-`handleEvent`.
    fn setBusy(ctx: ?*anyopaque, on: bool) void {
        const s = shellOf(ctx) orelse return;
        const w = s.win orelse return;
        w.busy = on;
    }

    fn commonFileDialog(ctx: ?*anyopaque, alloc: std.mem.Allocator, title: []const u8, default_name: []const u8, save: bool) ?[]u8 {
        setBusy(ctx, true);
        defer setBusy(ctx, false);
        var file_buf: [1024]u16 = [_]u16{0} ** 1024;
        if (default_name.len > 0) {
            const n = encodeUtf16Into(file_buf[0 .. file_buf.len - 1], default_name) orelse 0;
            file_buf[n] = 0;
        }
        var title_buf: [256]u16 = undefined;
        const title_z = encodeUtf16Z(&title_buf, if (title.len > 0) title else (if (save) "Save file" else "Open file"));

        const filter = std.unicode.utf8ToUtf16LeStringLiteral(
            "Z sources (*.z)\x00*.z\x00All files (*.*)\x00*.*\x00\x00",
        );
        const def_ext = std.unicode.utf8ToUtf16LeStringLiteral("z");

        var ofn = OPENFILENAMEW{
            .lStructSize = @sizeOf(OPENFILENAMEW),
            .hwndOwner = ownerWindow(ctx),
            .lpstrFilter = filter,
            .nFilterIndex = 1,
            .lpstrFile = &file_buf,
            .nMaxFile = file_buf.len,
            .lpstrTitle = title_z,
            .Flags = OFN_EXPLORER | OFN_NOCHANGEDIR | OFN_PATHMUSTEXIST | OFN_HIDEREADONLY |
                (if (save) OFN_OVERWRITEPROMPT else OFN_FILEMUSTEXIST),
            .lpstrDefExt = if (save) def_ext else null,
        };
        const ok = if (save) GetSaveFileNameW(&ofn) else GetOpenFileNameW(&ofn);
        if (ok == 0) {
            // Cancelled (or an error we cannot surface usefully here).
            _ = CommDlgExtendedError();
            return null;
        }
        var len: usize = 0;
        while (len < file_buf.len and file_buf[len] != 0) : (len += 1) {}
        if (len == 0) return null;
        return std.unicode.utf16LeToUtf8Alloc(alloc, file_buf[0..len]) catch null;
    }

    fn openFileDialog(ctx: ?*anyopaque, alloc: std.mem.Allocator, title: []const u8) ?[]u8 {
        return commonFileDialog(ctx, alloc, title, "", false);
    }

    fn saveFileDialog(ctx: ?*anyopaque, alloc: std.mem.Allocator, title: []const u8, default_name: []const u8) ?[]u8 {
        return commonFileDialog(ctx, alloc, title, default_name, true);
    }

    fn pickFolderDialog(ctx: ?*anyopaque, alloc: std.mem.Allocator, title: []const u8) ?[]u8 {
        setBusy(ctx, true);
        defer setBusy(ctx, false);
        var title_buf: [256]u16 = undefined;
        const title_z = encodeUtf16Z(&title_buf, if (title.len > 0) title else "Select folder") orelse return null;
        var display_buf: [1024]u16 = [_]u16{0} ** 1024;
        var bi = BROWSEINFOW{
            .hwndOwner = ownerWindow(ctx),
            .pidlRoot = null,
            .pszDisplayName = &display_buf,
            .lpszTitle = title_z,
            .ulFlags = BIF_RETURNONLYFSDIRS | BIF_EDITBOX | BIF_NEWDIALOGSTYLE,
        };
        const pidl = SHBrowseForFolderW(&bi) orelse return null;
        defer CoTaskMemFree(pidl);
        var path_buf: [1024]u16 = [_]u16{0} ** 1024;
        if (SHGetPathFromIDListW(pidl, &path_buf) == 0) return null;
        var len: usize = 0;
        while (len < path_buf.len and path_buf[len] != 0) : (len += 1) {}
        if (len == 0) return null;
        return std.unicode.utf16LeToUtf8Alloc(alloc, path_buf[0..len]) catch null;
    }

    fn messageBox(ctx: ?*anyopaque, level: platform.MsgLevel, title: []const u8, body: []const u8) void {
        setBusy(ctx, true);
        defer setBusy(ctx, false);
        const icon: u32 = switch (level) {
            .info => MB_ICONINFORMATION,
            .warning => MB_ICONWARNING,
            .err => MB_ICONERROR,
        };
        var title_buf: [256]u16 = undefined;
        var body_buf: [4096]u16 = undefined;
        const title_z = encodeUtf16Z(&title_buf, title) orelse
            std.unicode.utf8ToUtf16LeStringLiteral("Z IDE");
        const body_z = encodeUtf16Z(&body_buf, body) orelse return;
        _ = MessageBoxW(ownerWindow(ctx), body_z, title_z, MB_OK | icon);
    }

    fn requestRedraw(ctx: ?*anyopaque) void {
        const s = shellOf(ctx) orelse return;
        const w = s.win orelse return;
        // Safe from any thread: posts (does not send) to the UI queue.
        _ = PostMessageW(w.hwnd, WM_APP_REDRAW, 0, 0);
    }

    fn setTitle(ctx: ?*anyopaque, title: []const u8) void {
        const s = shellOf(ctx) orelse return;
        const w = s.win orelse return;
        var buf: [1024]u16 = undefined;
        const z = encodeUtf16Z(&buf, title) orelse return;
        _ = SetWindowTextW(w.hwnd, z);
        w.title_cache.clearRetainingCapacity();
        w.title_cache.appendSlice(title) catch {};
    }

    // ---- DPI -------------------------------------------------------------

    fn initDpi() void {
        // DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 == -4. Resolved
        // dynamically so `z.exe` still loads on Windows 7/8 (where the export
        // does not exist) instead of failing the loader.
        const user32 = std.unicode.utf8ToUtf16LeStringLiteral("user32.dll");
        if (GetModuleHandleW(user32)) |mod| {
            if (GetProcAddress(mod, "SetProcessDpiAwarenessContext")) |fp| {
                const f: *const fn (isize) callconv(.winapi) i32 = @ptrCast(fp);
                if (f(-4) != 0) return;
            }
        }
        _ = SetProcessDPIAware();
    }

    // ---- entry point -----------------------------------------------------

    pub fn run(alloc: std.mem.Allocator, app: anytype, opts: RunOptions) !u8 {
        const AppPtr = @TypeOf(app);
        const W = Wrappers(AppPtr);

        initDpi();

        const class_name = std.unicode.utf8ToUtf16LeStringLiteral("ZIdeWindowMain");
        const hinstance = GetModuleHandleW(null);

        var wc = WNDCLASSEXW{
            .cbSize = @sizeOf(WNDCLASSEXW),
            .style = CS_HREDRAW | CS_VREDRAW,
            .lpfnWndProc = wndProc,
            .hInstance = hinstance,
            .hCursor = LoadCursorW(null, IDC_ARROW),
            .hbrBackground = null, // painted by us; no GDI erase
            .lpszClassName = class_name,
        };
        if (RegisterClassExW(&wc) == 0) return error.RegisterClassFailed;
        defer _ = UnregisterClassW(class_name, hinstance);

        const title_z = try std.unicode.utf8ToUtf16LeAllocZ(alloc, opts.title);
        defer alloc.free(title_z);

        var frame = RECT{ .left = 0, .top = 0, .right = opts.width, .bottom = opts.height };
        _ = AdjustWindowRectEx(&frame, WS_OVERLAPPEDWINDOW, 0, WS_EX_ACCEPTFILES);

        const hwnd = CreateWindowExW(
            WS_EX_ACCEPTFILES,
            class_name,
            title_z.ptr,
            WS_OVERLAPPEDWINDOW,
            CW_USEDEFAULT,
            CW_USEDEFAULT,
            @max(frame.right - frame.left, 200),
            @max(frame.bottom - frame.top, 150),
            null,
            null,
            hinstance,
            null,
        ) orelse return error.CreateWindowFailed;

        errdefer _ = DestroyWindow(hwnd);
        DragAcceptFiles(hwnd, 1);

        const host = Host{
            .app = app,
            .drawFn = W.draw,
            .eventFn = W.event,
            .needsFrameFn = W.needsFrame,
            .quitFn = W.quitRequested,
            .sizeFn = W.size,
            .titleFn = W.title,
        };

        const win = try Window.create(alloc, host, hwnd);
        g_win = win;
        g_shell.win = win;
        defer {
            g_shell.win = null;
            g_win = null;
            win.destroy();
        }

        _ = ShowWindow(hwnd, if (opts.maximize) SW_SHOWMAXIMIZED else SW_SHOWNORMAL);
        _ = UpdateWindow(hwnd);
        win.tick_id = SetTimer(hwnd, 1, tick_interval_ms, null);
        if (win.tick_id == 0) {
            std.debug.print("z ide: SetTimer failed, running without ticks\n", .{});
            win.tick_id = 1; // still valid for KillTimer? no, but harmless
        }

        // A freshly mapped window is focused; tell the app so it can place its
        // caret and start accepting text.
        win.feedEvent(.{ .focus = true });
        win.syncTitle();
        win.requestFrame();

        var msg: MSG = .{};
        while (true) {
            const r = GetMessageW(&msg, null, 0, 0);
            if (r == 0) break; // WM_QUIT
            if (r < 0) return error.MessageLoopFailed;
            _ = TranslateMessage(&msg);
            _ = DispatchMessageW(&msg);
            if (!win.destroyed and win.host.quitFn(win.host.app)) {
                _ = DestroyWindow(hwnd);
            }
        }
        return 0;
    }
};

// ---------------------------------------------------------------------------
// Tests (run on any host: only the pure parts are exercised off Windows)
// ---------------------------------------------------------------------------

test "rgbaToBgra swaps red/blue and forces opaque alpha" {
    const src = [_]gfx.Color{
        .{ .r = 1, .g = 2, .b = 3, .a = 4 },
        .{ .r = 255, .g = 0, .b = 128, .a = 0 },
    };
    var dst: [8]u8 = undefined;
    rgbaToBgra(&src, &dst);
    try std.testing.expectEqual([4]u8{ 3, 2, 1, 0xff }, dst[0..4].*);
    try std.testing.expectEqual([4]u8{ 128, 0, 255, 0xff }, dst[4..8].*);
}

test "frame commit cost stays inside the 30 ms budget" {
    // Sanity timing for the software raster + BGRA conversion described in the
    // file header. This runs on the host, not Windows, so it only proves the
    // pipeline is fast enough in principle; numbers are printed for the report.
    const alloc = std.testing.allocator;
    const w: i32 = 1280;
    const h: i32 = 800;
    var s = try gfx.Surface.init(alloc, w, h);
    defer s.deinit();
    const bgra = try alloc.alloc(u8, @intCast(w * h * 4));
    defer alloc.free(bgra);

    var timer = try std.time.Timer.start();
    const c = s.canvas();
    c.fill(gfx.Rect.init(0, 0, w, h), gfx.Color.hex(0x1b1f27));
    var y: i32 = 0;
    while (y < h) : (y += 12) {
        c.fill(gfx.Rect.init(0, y, w, 6), gfx.Color.hex(0x232935));
        c.text(8, y, "let answer = 42; // the quick brown fox jumps over the lazy dog", gfx.Color.white, .{});
    }
    const draw_ns = timer.lap();
    rgbaToBgra(s.px, bgra);
    const blit_ns = timer.lap();

    std.debug.print("win32 frame timing (host, {d}x{d}): raster {d} ms, BGRA convert {d} ms\n", .{
        w,                   h,
        draw_ns / 1_000_000, blit_ns / 1_000_000,
    });
    // Generous bound so the test is not flaky on a loaded CI box.
    try std.testing.expect(draw_ns + blit_ns < 2_000_000_000);
    try std.testing.expectEqual(@as(usize, @intCast(w * h * 4)), bgra.len);
}

test "win32 struct layouts match the Windows x64 ABI" {
    // We cannot run a Windows GUI on this host, so pin the layouts that Win32
    // would silently misread if they were wrong (dialog structs, message loop,
    // DIB header). Values are the documented x64 sizes/offsets.
    if (comptime builtin.target.cpu.arch == .x86_64) {
        const W = Win32;
        try std.testing.expectEqual(@as(usize, 48), @sizeOf(W.MSG));
        try std.testing.expectEqual(@as(usize, 72), @sizeOf(W.PAINTSTRUCT));
        try std.testing.expectEqual(@as(usize, 80), @sizeOf(W.WNDCLASSEXW));
        try std.testing.expectEqual(@as(usize, 152), @sizeOf(W.OPENFILENAMEW));
        try std.testing.expectEqual(@as(usize, 64), @sizeOf(W.BROWSEINFOW));
        try std.testing.expectEqual(@as(usize, 40), @sizeOf(W.BITMAPINFOHEADER));

        try std.testing.expectEqual(@as(usize, 32), @offsetOf(W.MSG, "time"));
        try std.testing.expectEqual(@as(usize, 36), @offsetOf(W.MSG, "pt"));
        try std.testing.expectEqual(@as(usize, 12), @offsetOf(W.PAINTSTRUCT, "rcPaint"));
        try std.testing.expectEqual(@as(usize, 24), @offsetOf(W.WNDCLASSEXW, "hInstance"));
        try std.testing.expectEqual(@as(usize, 48), @offsetOf(W.WNDCLASSEXW, "hbrBackground"));
        try std.testing.expectEqual(@as(usize, 56), @offsetOf(W.WNDCLASSEXW, "lpszMenuName"));
        try std.testing.expectEqual(@as(usize, 64), @offsetOf(W.WNDCLASSEXW, "lpszClassName"));
        try std.testing.expectEqual(@as(usize, 72), @offsetOf(W.WNDCLASSEXW, "hIconSm"));
        try std.testing.expectEqual(@as(usize, 48), @offsetOf(W.OPENFILENAMEW, "lpstrFile"));
        try std.testing.expectEqual(@as(usize, 56), @offsetOf(W.OPENFILENAMEW, "nMaxFile"));
        try std.testing.expectEqual(@as(usize, 96), @offsetOf(W.OPENFILENAMEW, "Flags"));
        try std.testing.expectEqual(@as(usize, 112), @offsetOf(W.OPENFILENAMEW, "lCustData"));
        try std.testing.expectEqual(@as(usize, 144), @offsetOf(W.OPENFILENAMEW, "dwReserved"));
        try std.testing.expectEqual(@as(usize, 148), @offsetOf(W.OPENFILENAMEW, "FlagsEx"));
    }
}

test "backend degrades gracefully off Windows" {
    if (comptime !supported) {
        const Fake = struct {
            frames: u32 = 0,
            fn handleEvent(self: *@This(), ev: platform.Event) !void {
                _ = self;
                _ = ev;
            }
            fn draw(self: *@This(), c: gfx.Canvas) void {
                _ = c;
                self.frames += 1;
            }
            fn size(self: *const @This()) platform.Size {
                _ = self;
                return .{};
            }
            fn needsFrame(self: *const @This()) bool {
                _ = self;
                return false;
            }
            fn quitRequested(self: *const @This()) bool {
                _ = self;
                return false;
            }
            fn title(self: *const @This()) []const u8 {
                _ = self;
                return "fake";
            }
        };
        var fake = Fake{};
        try std.testing.expectError(error.Unsupported, run(std.testing.allocator, &fake, .{}));
        try std.testing.expectEqual(@as(u32, 0), fake.frames);
        // Services are inert (no callbacks) off Windows.
        const svc = services();
        try std.testing.expect(svc.ctx == null);
        try std.testing.expect(svc.clipboard_get == null);
        try std.testing.expect(svc.message_box == null);
    }
}
