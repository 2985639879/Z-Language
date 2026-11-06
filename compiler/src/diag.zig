//! Diagnostics: source files, spans, diagnostic bag and pretty rendering.
//!
//! All user-facing errors flow through this module so that `z check`,
//! `z build` and `z lint` share one format (§3.1.5, §6, §17.1).
//!
//! NOTE: this file is OWNED BY THE LEAD. Do not edit it without asking.

const std = @import("std");

pub const Severity = enum {
    err,
    warning,
    note,

    pub fn label(self: Severity) []const u8 {
        return switch (self) {
            .err => "error",
            .warning => "warning",
            .note => "note",
        };
    }
};

pub const Span = struct {
    line: u32 = 1, // 1-based
    col: u32 = 1, // 1-based
    len: u32 = 1, // byte length of the highlight

    pub fn merge(a: Span, b: Span) Span {
        if (b.line < a.line or (b.line == a.line and b.col < a.col)) return merge(b, a);
        if (a.line == b.line) {
            const end = @max(a.col + a.len, b.col + b.len);
            return .{ .line = a.line, .col = a.col, .len = end - a.col };
        }
        // multi-line: highlight to end of first line
        return .{ .line = a.line, .col = a.col, .len = 200 };
    }
};

pub const Diagnostic = struct {
    severity: Severity,
    /// Stable machine-readable code, e.g. "E0301" (owner/move errors) or
    /// "E0601" (error-handling errors). §17.2 / P2-6.
    code: []const u8,
    span: Span,
    message: []const u8,
    /// Optional secondary location (e.g. the move that invalidated a value).
    note_span: ?Span = null,
    note: ?[]const u8 = null,
};

/// A source file: path + contents + lazily computed line index.
pub const SourceFile = struct {
    path: []const u8,
    text: []const u8,
    line_starts: std.ArrayList(u32),

    pub fn init(alloc: std.mem.Allocator, path: []const u8, text: []const u8) !SourceFile {
        var self = SourceFile{
            .path = path,
            .text = text,
            .line_starts = std.ArrayList(u32).init(alloc),
        };
        try self.line_starts.append(0);
        for (text, 0..) |c, i| {
            if (c == '\n') try self.line_starts.append(@intCast(i + 1));
        }
        return self;
    }

    pub fn deinit(self: *SourceFile) void {
        self.line_starts.deinit();
    }

    /// Returns the 1-based line `line`, without the trailing newline.
    pub fn lineSlice(self: *const SourceFile, line: u32) []const u8 {
        if (line == 0 or line > self.line_starts.items.len) return "";
        const start = self.line_starts.items[line - 1];
        const end = if (line < self.line_starts.items.len)
            self.line_starts.items[line]
        else
            self.text.len;
        return std.mem.trimRight(u8, self.text[start..end], "\r\n");
    }
};

pub const DiagBag = struct {
    alloc: std.mem.Allocator,
    items: std.ArrayList(Diagnostic),
    error_count: usize = 0,
    warning_count: usize = 0,

    pub fn init(alloc: std.mem.Allocator) DiagBag {
        return .{ .alloc = alloc, .items = std.ArrayList(Diagnostic).init(alloc) };
    }

    pub fn deinit(self: *DiagBag) void {
        self.items.deinit();
    }

    pub fn add(self: *DiagBag, severity: Severity, code: []const u8, span: Span, message: []const u8) !void {
        try self.items.append(.{ .severity = severity, .code = code, .span = span, .message = message });
        switch (severity) {
            .err => self.error_count += 1,
            .warning => self.warning_count += 1,
            .note => {},
        }
    }

    pub fn errf(self: *DiagBag, code: []const u8, span: Span, comptime fmt: []const u8, args: anytype) !void {
        const msg = try std.fmt.allocPrint(self.alloc, fmt, args);
        try self.add(.err, code, span, msg);
    }

    pub fn warnf(self: *DiagBag, code: []const u8, span: Span, comptime fmt: []const u8, args: anytype) !void {
        const msg = try std.fmt.allocPrint(self.alloc, fmt, args);
        try self.add(.warning, code, span, msg);
    }

    /// Attach a note (secondary label) to the most recently emitted diagnostic.
    pub fn noteHere(self: *DiagBag, note_span: Span, comptime fmt: []const u8, args: anytype) !void {
        if (self.items.items.len == 0) return;
        const msg = try std.fmt.allocPrint(self.alloc, fmt, args);
        const last = &self.items.items[self.items.items.len - 1];
        last.note_span = note_span;
        last.note = msg;
    }

    pub fn hasErrors(self: *const DiagBag) bool {
        return self.error_count > 0;
    }

    /// Render the whole bag against `src` into `writer`.
    pub fn render(self: *const DiagBag, src: *const SourceFile, writer: anytype) !void {
        for (self.items.items) |d| {
            try writer.print("{s}:{d}:{d}: {s}[{s}]: {s}\n", .{
                src.path, d.span.line, d.span.col, d.severity.label(), d.code, d.message,
            });
            const line = src.lineSlice(d.span.line);
            if (line.len != 0) {
                try writer.print("  {d} | {s}\n", .{ d.span.line, line });
                try writer.writeAll("    | ");
                var i: u32 = 1;
                while (i < d.span.col) : (i += 1) try writer.writeByte(' ');
                const hi = @min(@max(d.span.len, 1), @max(@as(u32, 1), @as(u32, @intCast(line.len + 1)) -| d.span.col));
                var j: u32 = 0;
                while (j < hi) : (j += 1) try writer.writeByte('^');
                try writer.writeByte('\n');
            }
            if (d.note) |note| {
                if (d.note_span) |ns| {
                    try writer.print("  note: {s} ({d}:{d})\n", .{ note, ns.line, ns.col });
                } else {
                    try writer.print("  note: {s}\n", .{note});
                }
            }
        }
        try writer.print("{d} error(s), {d} warning(s)\n", .{ self.error_count, self.warning_count });
    }
};
