//! IDE platform boundary: input events and host services.
//!
//! The application core (`ide/app.zig`) never calls Win32 or filesystem APIs
//! that differ per platform directly for windowing; it consumes `Event`s and
//! calls the optional `Services` callbacks. Backends:
//!
//!   * `ide/win32.zig`     — real window + GDI + Win32 clipboard/dialogs (Windows)
//!   * `ide/offscreen.zig` — scripted events + PNG screenshots (tests, CI, Linux)
//!
//! OWNER: Lead (contract).

const std = @import("std");

pub const Size = struct { w: i32 = 1280, h: i32 = 800 };

pub const Key = enum {
    // printable ASCII arrives via Event.text; these are the named keys
    enter,
    tab,
    backspace,
    del,
    esc,
    left,
    right,
    up,
    down,
    home,
    end,
    page_up,
    page_down,
    insert,
    space,
    f1,
    f2,
    f3,
    f4,
    f5,
    f6,
    f7,
    f8,
    f9,
    f10,
    f11,
    f12,
};

pub const Modifiers = struct {
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,
};

pub const KeyEvent = struct {
    key: Key,
    mods: Modifiers = .{},
    /// True when the OS reported an auto-repeat.
    repeat: bool = false,
};

/// A printable character with Ctrl and/or Alt held (shortcut input).
pub const CharEvent = struct {
    /// ASCII (or Latin-1) code point of the key, unaffected by Ctrl/Alt.
    ch: u8,
    mods: Modifiers = .{},
    repeat: bool = false,
};

pub const MouseButton = enum { left, middle, right };

pub const MouseEvent = struct {
    x: i32,
    y: i32,
    button: MouseButton = .left,
    mods: Modifiers = .{},
    /// Number of clicks (2 = double click) for `mouse_down`.
    clicks: u8 = 1,
};

pub const Event = union(enum) {
    /// Named key press.
    key_down: KeyEvent,
    /// Plain text input (already UTF-8 encoded, IME-resolved, no Ctrl/Alt held).
    /// Ownership: the backend owns the buffer and it stays valid for the
    /// duration of the call.
    text: []const u8,
    /// A printable character pressed **with** Ctrl and/or Alt (shortcuts such as
    /// Ctrl+S, Ctrl+/, Ctrl+Alt+S). Shift is carried in `mods` so Ctrl+Shift+Z
    /// stays distinguishable from Ctrl+Z. Backends emit this instead of `.text`
    /// whenever any of Ctrl/Alt is down.
    key_char: CharEvent,
    mouse_down: MouseEvent,
    mouse_up: MouseEvent,
    mouse_move: MouseEvent,
    /// `amount` > 0 scrolls up (towards the top of the document).
    wheel: struct { x: i32, y: i32, amount: i32, mods: Modifiers = .{} },
    resize: Size,
    focus: bool,
    /// Window close requested (the app may veto by setting `app.running=false`
    /// after its own prompt; the backend only asks).
    close,
    files_dropped: []const []const u8,
    /// Periodic tick — used for debounced analysis, autosave, task polling.
    tick: u64,
};

/// Host services the app can call. All are optional so the offscreen backend can
/// leave them null.
pub const Services = struct {
    ctx: ?*anyopaque = null,

    clipboard_get: ?*const fn (ctx: ?*anyopaque, alloc: std.mem.Allocator) ?[]u8 = null,
    clipboard_set: ?*const fn (ctx: ?*anyopaque, text: []const u8) void = null,

    /// Native "open file" dialog. Returned slice is allocated with `alloc`.
    open_file_dialog: ?*const fn (ctx: ?*anyopaque, alloc: std.mem.Allocator, title: []const u8) ?[]u8 = null,
    save_file_dialog: ?*const fn (ctx: ?*anyopaque, alloc: std.mem.Allocator, title: []const u8, default_name: []const u8) ?[]u8 = null,
    pick_folder_dialog: ?*const fn (ctx: ?*anyopaque, alloc: std.mem.Allocator, title: []const u8) ?[]u8 = null,

    message_box: ?*const fn (ctx: ?*anyopaque, level: MsgLevel, title: []const u8, body: []const u8) void = null,
    /// Ask the backend for a redraw (async work finished, etc).
    request_redraw: ?*const fn (ctx: ?*anyopaque) void = null,
    /// Update the window title.
    set_title: ?*const fn (ctx: ?*anyopaque, title: []const u8) void = null,

    pub fn clipboardGet(self: Services, alloc: std.mem.Allocator) ?[]u8 {
        const f = self.clipboard_get orelse return null;
        return f(self.ctx, alloc);
    }

    pub fn clipboardSet(self: Services, text: []const u8) void {
        const f = self.clipboard_set orelse return;
        f(self.ctx, text);
    }

    pub fn openFile(self: Services, alloc: std.mem.Allocator, title: []const u8) ?[]u8 {
        const f = self.open_file_dialog orelse return null;
        return f(self.ctx, alloc, title);
    }

    pub fn saveFile(self: Services, alloc: std.mem.Allocator, title: []const u8, default_name: []const u8) ?[]u8 {
        const f = self.save_file_dialog orelse return null;
        return f(self.ctx, alloc, title, default_name);
    }

    pub fn pickFolder(self: Services, alloc: std.mem.Allocator, title: []const u8) ?[]u8 {
        const f = self.pick_folder_dialog orelse return null;
        return f(self.ctx, alloc, title);
    }

    pub fn messageBox(self: Services, level: MsgLevel, title: []const u8, body: []const u8) void {
        const f = self.message_box orelse return;
        f(self.ctx, level, title, body);
    }

    pub fn invalidate(self: Services) void {
        const f = self.request_redraw orelse return;
        f(self.ctx);
    }

    pub fn setTitle(self: Services, title: []const u8) void {
        const f = self.set_title orelse return;
        f(self.ctx, title);
    }
};

pub const MsgLevel = enum { info, warning, err };

test "char event carries modifiers" {
    const ev = Event{ .key_char = .{ .ch = 'z', .mods = .{ .ctrl = true, .shift = true } } };
    switch (ev) {
        .key_char => |c| {
            try std.testing.expectEqual(@as(u8, 'z'), c.ch);
            try std.testing.expect(c.mods.ctrl and c.mods.shift);
        },
        else => return error.WrongVariant,
    }
}

test "services with no backend are inert" {
    const s = Services{};
    try std.testing.expect(s.clipboardGet(std.testing.allocator) == null);
    s.clipboardSet("x");
    s.messageBox(.info, "t", "b");
    s.invalidate();
    s.setTitle("t");
}
