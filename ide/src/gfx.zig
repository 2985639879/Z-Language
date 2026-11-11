//! IDE graphics layer — colors, rectangles, an abstract `Canvas` and an
//! offscreen RGBA surface with a dependency-free PNG writer.
//!
//! Design: the IDE never talks to GDI/HDC directly. Everything is drawn through
//! `Canvas`, so the same widget/editor code renders into
//!   1. a Win32 window (GDI backend, `ide/win32.zig`), and
//!   2. an offscreen RGBA buffer (`Surface` below) used by `z ide --screenshot`
//!      and the scripted UI tests.
//!
//! OWNER: Lead (contract). Widgets/editor/app may rely on the signatures here;
//! changing them requires a note to the Lead.

const std = @import("std");
const font = @import("font.zig");

/// Straight (non-premultiplied) RGBA8 color.
pub const Color = extern struct {
    r: u8 = 0,
    g: u8 = 0,
    b: u8 = 0,
    a: u8 = 255,

    pub const black = Color{ .r = 0, .g = 0, .b = 0, .a = 255 };
    pub const white = Color{ .r = 255, .g = 255, .b = 255, .a = 255 };
    pub const transparent = Color{ .r = 0, .g = 0, .b = 0, .a = 0 };

    /// `0xRRGGBB` -> opaque color.
    pub fn hex(v: u32) Color {
        return .{
            .r = @truncate((v >> 16) & 0xff),
            .g = @truncate((v >> 8) & 0xff),
            .b = @truncate(v & 0xff),
            .a = 255,
        };
    }

    pub fn rgba(v: u32, a: u8) Color {
        var c = hex(v);
        c.a = a;
        return c;
    }

    pub fn withAlpha(self: Color, a: u8) Color {
        return .{ .r = self.r, .g = self.g, .b = self.b, .a = a };
    }

    /// Linear interpolation; `t` is 0..255 (0 => `a`, 255 => `b`).
    pub fn mix(a: Color, b: Color, t: u8) Color {
        const w: u16 = @as(u16, t) + 1;
        const iw: u16 = 256 - w;
        return .{
            .r = @truncate((@as(u16, a.r) * iw + @as(u16, b.r) * w) >> 8),
            .g = @truncate((@as(u16, a.g) * iw + @as(u16, b.g) * w) >> 8),
            .b = @truncate((@as(u16, a.b) * iw + @as(u16, b.b) * w) >> 8),
            .a = @truncate((@as(u16, a.a) * iw + @as(u16, b.a) * w) >> 8),
        };
    }

    /// Source-over blending (both straight alpha).
    pub fn over(dst: Color, src: Color) Color {
        if (src.a == 255) return src;
        if (src.a == 0) return dst;
        const sa: u32 = src.a;
        const da: u32 = dst.a;
        const out_a: u32 = sa + (da * (255 - sa)) / 255;
        if (out_a == 0) return Color.transparent;
        const Ctx = struct {
            sa: u32,
            da: u32,
            out_a: u32,
            fn f(self: @This(), s: u8, d: u8) u8 {
                const num: u32 = @as(u32, s) * self.sa * 255 + @as(u32, d) * self.da * (255 - self.sa);
                const v = num / (self.out_a * 255);
                return if (v > 255) 255 else @intCast(v);
            }
        };
        const ctx = Ctx{ .sa = sa, .da = da, .out_a = out_a };
        return .{ .r = ctx.f(src.r, dst.r), .g = ctx.f(src.g, dst.g), .b = ctx.f(src.b, dst.b), .a = @intCast(out_a) };
    }

    pub fn eql(a: Color, b: Color) bool {
        return a.r == b.r and a.g == b.g and a.b == b.b and a.a == b.a;
    }
};

/// Integer pixel rectangle. `isEmpty` when `w <= 0 or h <= 0`.
pub const Rect = extern struct {
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,

    pub fn init(x: i32, y: i32, w: i32, h: i32) Rect {
        return .{ .x = x, .y = y, .w = w, .h = h };
    }

    pub fn at(x: i32, y: i32) Rect {
        return .{ .x = x, .y = y, .w = 0, .h = 0 };
    }

    pub fn right(self: Rect) i32 {
        return self.x + self.w;
    }

    pub fn bottom(self: Rect) i32 {
        return self.y + self.h;
    }

    pub fn isEmpty(self: Rect) bool {
        return self.w <= 0 or self.h <= 0;
    }

    pub fn contains(self: Rect, px: i32, py: i32) bool {
        return px >= self.x and py >= self.y and px < self.right() and py < self.bottom();
    }

    pub fn inset(self: Rect, d: i32) Rect {
        return .{ .x = self.x + d, .y = self.y + d, .w = self.w - 2 * d, .h = self.h - 2 * d };
    }

    pub fn insetHV(self: Rect, dh: i32, dv: i32) Rect {
        return .{ .x = self.x + dh, .y = self.y + dv, .w = self.w - 2 * dh, .h = self.h - 2 * dv };
    }

    pub fn offset(self: Rect, dx: i32, dy: i32) Rect {
        return .{ .x = self.x + dx, .y = self.y + dy, .w = self.w, .h = self.h };
    }

    pub fn intersect(a: Rect, b: Rect) Rect {
        const x0 = @max(a.x, b.x);
        const y0 = @max(a.y, b.y);
        const x1 = @min(a.right(), b.right());
        const y1 = @min(a.bottom(), b.bottom());
        return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
    }

    pub fn containsRect(self: Rect, other: Rect) bool {
        return other.x >= self.x and other.y >= self.y and other.right() <= self.right() and other.bottom() <= self.bottom();
    }

    pub fn eql(a: Rect, b: Rect) bool {
        return a.x == b.x and a.y == b.y and a.w == b.w and a.h == b.h;
    }

    /// Split off a strip of height `h` from the top; returns `{ strip, rest }`.
    pub fn cutTop(self: Rect, h: i32) [2]Rect {
        const hh = @min(h, self.h);
        return .{ .{ .x = self.x, .y = self.y, .w = self.w, .h = hh }, .{ .x = self.x, .y = self.y + hh, .w = self.w, .h = self.h - hh } };
    }

    /// Split off a strip of width `w` from the left; returns `{ strip, rest }`.
    pub fn cutLeft(self: Rect, w: i32) [2]Rect {
        const ww = @min(w, self.w);
        return .{ .{ .x = self.x, .y = self.y, .w = ww, .h = self.h }, .{ .x = self.x + ww, .y = self.y, .w = self.w - ww, .h = self.h } };
    }

    pub fn cutRight(self: Rect, w: i32) [2]Rect {
        const ww = @min(w, self.w);
        return .{ .{ .x = self.right() - ww, .y = self.y, .w = ww, .h = self.h }, .{ .x = self.x, .y = self.y, .w = self.w - ww, .h = self.h } };
    }

    pub fn cutBottom(self: Rect, h: i32) [2]Rect {
        const hh = @min(h, self.h);
        return .{ .{ .x = self.x, .y = self.bottom() - hh, .w = self.w, .h = hh }, .{ .x = self.x, .y = self.y, .w = self.w, .h = self.h - hh } };
    }
};

/// Text rendering options. `scale` is an integer pixel multiplier.
pub const TextOpt = struct {
    scale: u8 = 1,
    bold: bool = false,
    /// Draw a 1px shadow/outline for readability over busy backgrounds.
    shadow: bool = false,
};

/// Abstract drawing target.
pub const Canvas = struct {
    ctx: *anyopaque,
    vt: *const VTable,

    pub const VTable = struct {
        fill: *const fn (ctx: *anyopaque, r: Rect, c: Color) void,
        text: *const fn (ctx: *anyopaque, x: i32, y: i32, s: []const u8, c: Color, o: TextOpt) void,
        textWidth: *const fn (ctx: *anyopaque, s: []const u8, o: TextOpt) i32,
        textHeight: *const fn (ctx: *anyopaque, o: TextOpt) i32,
        pushClip: *const fn (ctx: *anyopaque, r: Rect) void,
        popClip: *const fn (ctx: *anyopaque) void,
    };

    pub inline fn fill(self: Canvas, r: Rect, c: Color) void {
        if (r.isEmpty()) return;
        self.vt.fill(self.ctx, r, c);
    }

    /// Draw UTF-8 text with the top-left corner at (x, y).
    pub inline fn text(self: Canvas, x: i32, y: i32, s: []const u8, c: Color, o: TextOpt) void {
        if (s.len == 0) return;
        self.vt.text(self.ctx, x, y, s, c, o);
    }

    pub inline fn textAt(self: Canvas, pos: Rect, s: []const u8, c: Color, o: TextOpt) void {
        self.text(pos.x, pos.y, s, c, o);
    }

    /// Right-aligned text inside `r`.
    pub fn textRight(self: Canvas, r: Rect, s: []const u8, c: Color, o: TextOpt) void {
        const w = self.textWidth(s, o);
        self.text(r.right() - w, r.y, s, c, o);
    }

    /// Right-aligned, vertically centred text inside `r`.
    pub fn textRightVCenter(self: Canvas, r: Rect, s: []const u8, c: Color, o: TextOpt) void {
        const w = self.textWidth(s, o);
        const th = self.textHeight(o);
        self.text(r.right() - w, r.y + @divTrunc(r.h - th, 2), s, c, o);
    }

    /// Centred text inside `r`.
    pub fn textCenter(self: Canvas, r: Rect, s: []const u8, c: Color, o: TextOpt) void {
        const w = self.textWidth(s, o);
        const th = self.textHeight(o);
        self.text(r.x + @divTrunc(r.w - w, 2), r.y + @divTrunc(r.h - th, 2), s, c, o);
    }

    /// Draw `s` clipped to `max_w` pixels, appending "…" when truncated.
    pub fn textEllipsized(self: Canvas, x: i32, y: i32, s: []const u8, c: Color, o: TextOpt, max_w: i32) void {
        if (max_w <= 0) return;
        if (self.textWidth(s, o) <= max_w) {
            self.text(x, y, s, c, o);
            return;
        }
        const dot_w = self.textWidth("...", o);
        var i: usize = 0;
        var used: i32 = 0;
        while (i < s.len) {
            const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
            const nxt = @min(len, s.len - i);
            const w = self.textWidth(s[i .. i + nxt], o);
            if (used + w + dot_w > max_w) break;
            used += w;
            i += nxt;
        }
        if (i > 0) self.text(x, y, s[0..i], c, o);
        self.text(x + used, y, "...", c, o);
    }

    /// Vertically centred single line inside `r`.
    pub fn textVCenter(self: Canvas, r: Rect, s: []const u8, c: Color, o: TextOpt) void {
        const th = self.textHeight(o);
        self.text(r.x, r.y + @divTrunc(r.h - th, 2), s, c, o);
    }

    pub inline fn textWidth(self: Canvas, s: []const u8, o: TextOpt) i32 {
        return self.vt.textWidth(self.ctx, s, o);
    }

    pub inline fn textHeight(self: Canvas, o: TextOpt) i32 {
        return self.vt.textHeight(self.ctx, o);
    }

    pub inline fn pushClip(self: Canvas, r: Rect) void {
        self.vt.pushClip(self.ctx, r);
    }

    pub inline fn popClip(self: Canvas) void {
        self.vt.popClip(self.ctx);
    }

    pub fn hline(self: Canvas, x: i32, y: i32, w: i32, c: Color) void {
        self.fill(.init(x, y, w, 1), c);
    }

    pub fn vline(self: Canvas, x: i32, y: i32, h: i32, c: Color) void {
        self.fill(.init(x, y, 1, h), c);
    }

    /// 1px outline of `r`.
    pub fn frame(self: Canvas, r: Rect, c: Color) void {
        if (r.isEmpty()) return;
        self.fill(.init(r.x, r.y, r.w, 1), c);
        self.fill(.init(r.x, r.bottom() - 1, r.w, 1), c);
        self.fill(.init(r.x, r.y, 1, r.h), c);
        self.fill(.init(r.right() - 1, r.y, 1, r.h), c);
    }

    /// Filled rect plus 1px border.
    pub fn panel(self: Canvas, r: Rect, bg: Color, border: Color) void {
        self.fill(r, bg);
        self.frame(r, border);
    }

    /// Vertical gradient — used by title/tab bars. Cheap: one fill per row.
    pub fn vgradient(self: Canvas, r: Rect, top: Color, bottom: Color) void {
        if (r.isEmpty()) return;
        var i: i32 = 0;
        while (i < r.h) : (i += 1) {
            const t: u8 = if (r.h <= 1) 0 else @intCast(@divTrunc(@as(i64, i) * 255, r.h - 1));
            self.fill(.init(r.x, r.y + i, r.w, 1), Color.mix(top, bottom, t));
        }
    }

    pub fn checkerboard(self: Canvas, r: Rect, a: Color, b: Color, cell: i32) void {
        self.fill(r, a);
        var y = r.y;
        var row: i32 = 0;
        while (y < r.bottom()) : ({
            y += cell;
            row += 1;
        }) {
            var x = r.x + @mod(row, 2) * cell;
            while (x < r.right()) : (x += cell * 2) {
                self.fill(Rect.intersect(r, .init(x, y, cell, cell)), b);
            }
        }
    }
};

// ---------------------------------------------------------------------------
// Offscreen surface
// ---------------------------------------------------------------------------

/// An RGBA8 framebuffer that can act as a `Canvas`. Used for screenshots, the
/// scripted UI tests and (optionally) software presentation on odd targets.
pub const Surface = struct {
    alloc: std.mem.Allocator,
    width: i32,
    height: i32,
    px: []Color,
    clips: std.ArrayList(Rect),
    cursor_x: i32 = 0,
    cursor_y: i32 = 0,
    cursor_on: bool = false,

    pub fn init(alloc: std.mem.Allocator, width: i32, height: i32) !Surface {
        const w: usize = @intCast(@max(width, 1));
        const h: usize = @intCast(@max(height, 1));
        const px = try alloc.alloc(Color, w * h);
        @memset(px, Color.black);
        var clips = std.ArrayList(Rect).init(alloc);
        try clips.append(.init(0, 0, @intCast(w), @intCast(h)));
        return .{ .alloc = alloc, .width = @intCast(w), .height = @intCast(h), .px = px, .clips = clips };
    }

    pub fn deinit(self: *Surface) void {
        self.alloc.free(self.px);
        self.clips.deinit();
        self.* = undefined;
    }

    pub fn resize(self: *Surface, width: i32, height: i32) !void {
        const w: usize = @intCast(@max(width, 1));
        const h: usize = @intCast(@max(height, 1));
        self.alloc.free(self.px);
        self.px = try self.alloc.alloc(Color, w * h);
        @memset(self.px, Color.black);
        self.width = @intCast(w);
        self.height = @intCast(h);
        self.clips.clearRetainingCapacity();
        try self.clips.append(.init(0, 0, @intCast(w), @intCast(h)));
    }

    pub fn canvas(self: *Surface) Canvas {
        return .{ .ctx = @ptrCast(self), .vt = &vtable };
    }

    pub fn clip(self: *const Surface) Rect {
        if (self.clips.items.len == 0) return .init(0, 0, self.width, self.height);
        return self.clips.items[self.clips.items.len - 1];
    }

    pub fn at(self: *const Surface, x: i32, y: i32) Color {
        if (x < 0 or y < 0 or x >= self.width or y >= self.height) return Color.black;
        return self.px[@as(usize, @intCast(y)) * @as(usize, @intCast(self.width)) + @as(usize, @intCast(x))];
    }

    pub fn putBlend(self: *Surface, x: i32, y: i32, c: Color) void {
        if (x < 0 or y < 0 or x >= self.width or y >= self.height) return;
        const idx = @as(usize, @intCast(y)) * @as(usize, @intCast(self.width)) + @as(usize, @intCast(x));
        self.px[idx] = Color.over(self.px[idx], c);
    }

    fn vtFill(ctx: *anyopaque, r: Rect, c: Color) void {
        const self: *Surface = @ptrCast(@alignCast(ctx));
        const area = Rect.intersect(r, self.clip()).intersect(.init(0, 0, self.width, self.height));
        if (area.isEmpty()) return;
        var y = area.y;
        while (y < area.bottom()) : (y += 1) {
            var x = area.x;
            while (x < area.right()) : (x += 1) self.putBlend(x, y, c);
        }
    }

    fn vtText(ctx: *anyopaque, x: i32, y: i32, s: []const u8, c: Color, o: TextOpt) void {
        const self: *Surface = @ptrCast(@alignCast(ctx));
        const scale: i32 = @max(1, o.scale);
        const adv = font.advance(o.scale, o.bold);
        var cx = x;
        var i: usize = 0;
        while (i < s.len) {
            const cp_len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
            const ch: u21 = if (i + cp_len <= s.len)
                (std.unicode.utf8Decode(s[i .. i + cp_len]) catch '?')
            else
                '?';
            const g = font.glyph(ch);
            const width = font.glyphWidth(o.scale, o.bold);
            const height = font.glyphHeight(o.scale);
            var gy: i32 = 0;
            while (gy < height) : (gy += 1) {
                var gx: i32 = 0;
                while (gx < width) : (gx += 1) {
                    if (font.pixel(g, @intCast(gx), @intCast(gy), o.scale, o.bold)) {
                        const px = cx + gx;
                        const py = y + gy;
                        if (o.shadow) self.putBlend(px + scale, py + scale, Color.rgba(0x000000, 160));
                        self.putBlend(px, py, c);
                    }
                }
            }
            cx += adv;
            i += cp_len;
        }
        self.cursor_x = cx;
        self.cursor_y = y;
    }

    fn vtTextWidth(ctx: *anyopaque, s: []const u8, o: TextOpt) i32 {
        _ = ctx;
        return font.textWidth(s, o.scale, o.bold);
    }

    fn vtTextHeight(ctx: *anyopaque, o: TextOpt) i32 {
        _ = ctx;
        return font.glyphHeight(o.scale) + o.scale;
    }

    fn vtPushClip(ctx: *anyopaque, r: Rect) void {
        const self: *Surface = @ptrCast(@alignCast(ctx));
        const merged = Rect.intersect(r, self.clip());
        self.clips.append(merged) catch {};
    }

    fn vtPopClip(ctx: *anyopaque) void {
        const self: *Surface = @ptrCast(@alignCast(ctx));
        if (self.clips.items.len > 1) _ = self.clips.pop();
    }

    const vtable = Canvas.VTable{
        .fill = vtFill,
        .text = vtText,
        .textWidth = vtTextWidth,
        .textHeight = vtTextHeight,
        .pushClip = vtPushClip,
        .popClip = vtPopClip,
    };

    // -----------------------------------------------------------------------
    // PNG output (RGB8, zlib "stored" deflate — no external deps)
    // -----------------------------------------------------------------------

    pub fn writePng(self: *const Surface, path: []const u8) !void {
        var file = try std.fs.cwd().createFile(path, .{});
        defer file.close();
        var bw = std.io.bufferedWriter(file.writer());
        try writePngTo(self, bw.writer());
        try bw.flush();
    }

    pub fn writePngBytes(self: *const Surface, alloc: std.mem.Allocator) ![]u8 {
        var list = std.ArrayList(u8).init(alloc);
        try writePngTo(self, list.writer());
        return list.toOwnedSlice();
    }

    fn writePngTo(self: *const Surface, w: anytype) !void {
        // Raw scanlines: filter byte 0 + RGB triplets.
        const stride: usize = @as(usize, @intCast(self.width)) * 3 + 1;
        const raw_len: usize = stride * @as(usize, @intCast(self.height));
        const raw = try self.alloc.alloc(u8, raw_len);
        defer self.alloc.free(raw);
        var yi: usize = 0;
        while (yi < @as(usize, @intCast(self.height))) : (yi += 1) {
            const off = yi * stride;
            raw[off] = 0;
            var xi: usize = 0;
            while (xi < @as(usize, @intCast(self.width))) : (xi += 1) {
                const c = self.px[yi * @as(usize, @intCast(self.width)) + xi];
                raw[off + 1 + xi * 3] = c.r;
                raw[off + 2 + xi * 3] = c.g;
                raw[off + 3 + xi * 3] = c.b;
            }
        }

        try w.writeAll(&[_]u8{ 0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a });

        // IHDR
        var ihdr: [13]u8 = undefined;
        std.mem.writeInt(u32, ihdr[0..4], @intCast(self.width), .big);
        std.mem.writeInt(u32, ihdr[4..8], @intCast(self.height), .big);
        ihdr[8] = 8; // bit depth
        ihdr[9] = 2; // color type: truecolor
        ihdr[10] = 0;
        ihdr[11] = 0;
        ihdr[12] = 0;
        try writeChunk(w, "IHDR", &ihdr);

        // IDAT: zlib header + stored blocks + adler32
        var z = std.ArrayList(u8).init(self.alloc);
        defer z.deinit();
        try z.appendSlice(&[_]u8{ 0x78, 0x01 });
        var pos: usize = 0;
        while (pos < raw.len) {
            const chunk_len = @min(raw.len - pos, 65535);
            const final: u8 = if (pos + chunk_len >= raw.len) 1 else 0;
            try z.append(final);
            try z.append(@truncate(chunk_len & 0xff));
            try z.append(@truncate((chunk_len >> 8) & 0xff));
            const nlen: u16 = @intCast(~@as(u16, @intCast(chunk_len)) & 0xffff);
            try z.append(@truncate(nlen & 0xff));
            try z.append(@truncate((nlen >> 8) & 0xff));
            try z.appendSlice(raw[pos .. pos + chunk_len]);
            pos += chunk_len;
        }
        var a: u32 = 1;
        var b: u32 = 0;
        for (raw) |byte| {
            a = (a + byte) % 65521;
            b = (b + a) % 65521;
        }
        const adler: u32 = (b << 16) | a;
        try z.append(@truncate((adler >> 24) & 0xff));
        try z.append(@truncate((adler >> 16) & 0xff));
        try z.append(@truncate((adler >> 8) & 0xff));
        try z.append(@truncate(adler & 0xff));
        try writeChunk(w, "IDAT", z.items);

        // IEND
        try writeChunk(w, "IEND", &.{});
    }

    fn writeChunk(w: anytype, kind: []const u8, data: []const u8) !void {
        var hdr: [4]u8 = undefined;
        std.mem.writeInt(u32, &hdr, @intCast(data.len), .big);
        try w.writeAll(&hdr);
        try w.writeAll(kind);
        try w.writeAll(data);
        var crc = std.hash.Crc32.init();
        crc.update(kind);
        crc.update(data);
        var out: [4]u8 = undefined;
        std.mem.writeInt(u32, &out, crc.final(), .big);
        try w.writeAll(&out);
    }
};

/// A Canvas that swallows everything — handy for measuring layouts in tests.
pub const NullCanvas = struct {
    scratch: *Surface,

    fn nf(ctx: *anyopaque, r: Rect, c: Color) void {
        _ = ctx;
        _ = r;
        _ = c;
    }
    fn nt(ctx: *anyopaque, x: i32, y: i32, s: []const u8, c: Color, o: TextOpt) void {
        _ = ctx;
        _ = x;
        _ = y;
        _ = s;
        _ = c;
        _ = o;
    }
    fn nw(ctx: *anyopaque, s: []const u8, o: TextOpt) i32 {
        _ = ctx;
        return font.textWidth(s, o.scale, o.bold);
    }
    fn nh(ctx: *anyopaque, o: TextOpt) i32 {
        _ = ctx;
        return font.glyphHeight(o.scale) + o.scale;
    }
    fn nc(ctx: *anyopaque, r: Rect) void {
        _ = ctx;
        _ = r;
    }
    fn np(ctx: *anyopaque) void {
        _ = ctx;
    }
    const vtable = Canvas.VTable{
        .fill = nf,
        .text = nt,
        .textWidth = nw,
        .textHeight = nh,
        .pushClip = nc,
        .popClip = np,
    };

    pub fn canvas(self: *NullCanvas) Canvas {
        return .{ .ctx = @ptrCast(self), .vt = &vtable };
    }
};

test "color helpers" {
    try std.testing.expect(Color.eql(Color.hex(0x102030), Color{ .r = 0x10, .g = 0x20, .b = 0x30, .a = 255 }));
    const mid = Color.mix(Color.black, Color.white, 128);
    try std.testing.expect(mid.r > 100 and mid.r < 155);
    const blended = Color.over(Color{ .r = 0, .g = 0, .b = 0, .a = 255 }, Color{ .r = 255, .g = 255, .b = 255, .a = 128 });
    try std.testing.expect(blended.r > 120 and blended.r < 135);
}

test "rect helpers" {
    const a = Rect.init(0, 0, 100, 50);
    const top, const rest = a.cutTop(20);
    try std.testing.expectEqual(@as(i32, 20), top.h);
    try std.testing.expectEqual(@as(i32, 30), rest.h);
    const i = Rect.intersect(a, Rect.init(50, 25, 100, 100));
    try std.testing.expectEqual(Rect.init(50, 25, 50, 25), i);
    try std.testing.expect(a.contains(99, 49));
    try std.testing.expect(!a.contains(100, 49));
}

test "surface draws and encodes a png" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var s = try Surface.init(alloc, 32, 16);
    const c = s.canvas();
    c.fill(Rect.init(0, 0, 32, 16), Color.hex(0x202020));
    c.fill(Rect.init(2, 2, 10, 10), Color.hex(0xff0000));
    c.text(2, 2, "Z!", Color.white, .{});
    try std.testing.expect(Color.eql(Color.hex(0xff0000), s.at(5, 5)));
    const bytes = try s.writePngBytes(alloc);
    try std.testing.expect(bytes.len > 64);
    try std.testing.expectEqual(@as(u8, 0x89), bytes[0]);
    try std.testing.expectEqualStrings("PNG", bytes[1..4]);
}
