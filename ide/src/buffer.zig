//! IDE text buffer — the authoritative in-memory representation of one file.
//!
//! Model: a `Buffer` is a list of lines **without** line terminators. The
//! document's end-of-line style (`lf` / `crlf`) is remembered separately so a
//! CRLF file round-trips through `loadFile`/`saveFile` byte-identically.
//!
//! Columns (`Pos.col`) are **UTF-8 byte columns**, 0-based, matching the byte
//! offsets the lexer/parser report. Every position-taking operation clamps, so
//! a stale cursor can never panic the IDE.
//!
//! Undo/redo uses whole-text snapshots (`states`), capped at
//! `max_undo_steps` steps + the current state and a byte budget. Snapshots join
//! lines with `'\n'`; the current `eol` is *not* part of a snapshot, so undoing
//! never rewrites a CRLF file as LF.
//!
//! OWNER: editor (`ide-editor`). Contract: `docs/ide-architecture.md` §4.
//! No allocation happens during drawing; this module is pure data + file I/O.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Document end-of-line style.
pub const Eol = enum {
    lf,
    crlf,

    /// The bytes written between lines.
    pub fn seq(self: Eol) []const u8 {
        return switch (self) {
            .lf => "\n",
            .crlf => "\r\n",
        };
    }
};

/// A position in the document. `line` is a 0-based line index, `col` a 0-based
/// **UTF-8 byte** offset inside that line.
pub const Pos = struct {
    line: u32 = 0,
    col: u32 = 0,

    pub fn init(line: u32, col: u32) Pos {
        return .{ .line = line, .col = col };
    }

    pub fn eql(a: Pos, b: Pos) bool {
        return a.line == b.line and a.col == b.col;
    }

    /// `a` is strictly before `b`.
    pub fn lt(a: Pos, b: Pos) bool {
        if (a.line != b.line) return a.line < b.line;
        return a.col < b.col;
    }

    pub fn lte(a: Pos, b: Pos) bool {
        return a.eql(b) or a.lt(b);
    }

    /// `{ before, after }` — the two positions in document order.
    pub fn order(a: Pos, b: Pos) [2]Pos {
        return if (a.lte(b)) .{ a, b } else .{ b, a };
    }
};

/// Caret plus optional selection anchor. `anchor == null` means "no selection".
pub const Cursor = struct {
    head: Pos = .{},
    anchor: ?Pos = null,

    /// The ordered selection range, or `null` when nothing is selected.
    pub fn range(self: Cursor) ?[2]Pos {
        const a = self.anchor orelse return null;
        if (a.eql(self.head)) return null;
        return Pos.order(a, self.head);
    }

    pub fn hasSelection(self: Cursor) bool {
        return self.range() != null;
    }
};

/// Result of `Buffer.wordAt`.
pub const WordRange = struct {
    start: Pos,
    end: Pos,
    /// Borrowed from the buffer's line storage — valid until the next mutation.
    text: []const u8,

    pub fn isEmpty(self: WordRange) bool {
        return self.text.len == 0;
    }
};

pub const Stats = struct {
    lines: u32 = 0,
    bytes: usize = 0,
};

/// One replacement: delete `[from, to)` and insert `text` there.
pub const Edit = struct {
    from: Pos = .{},
    to: Pos = .{},
    text: []const u8 = "",
};

/// Maximum number of undo *steps* kept (200 snapshots behind the current one).
pub const max_undo_steps: usize = 200;
/// Soft memory budget for the undo history; oldest snapshots are dropped first.
pub const max_undo_bytes: usize = 64 * 1024 * 1024;
/// Refuse to open anything bigger than this (the undo model is snapshot based).
pub const max_file_bytes: usize = 128 * 1024 * 1024;

/// Horizontal tab width in spaces (the Z style guide mandates 4).
pub const indent_unit: u8 = 4;

pub const Buffer = struct {
    alloc: Allocator,
    /// Lines, never containing a line terminator.
    lines: std.ArrayList(std.ArrayList(u8)),
    /// Absolute or project-relative path; `""` for an untitled buffer. Owned.
    path: []const u8 = "",
    eol: Eol = .lf,
    dirty: bool = false,
    /// Bumped on every content change, for language-service cache invalidation.
    version: u64 = 0,

    /// Undo snapshots (full text, lines joined by '\n'); `states[idx]` is the
    /// current content. `states[idx+1..]` is the redo tail.
    states: std.ArrayList([]u8),
    idx: usize = 0,
    /// Snapshot index that matches the bytes on disk (`null` = never saved).
    saved_idx: ?usize = null,

    // -- construction -------------------------------------------------------

    pub fn init(alloc: Allocator) !Buffer {
        var self = Buffer{
            .alloc = alloc,
            .lines = std.ArrayList(std.ArrayList(u8)).init(alloc),
            .states = std.ArrayList([]u8).init(alloc),
        };
        errdefer self.deinit();
        try self.lines.append(std.ArrayList(u8).init(alloc));
        try self.states.append(try alloc.dupe(u8, ""));
        return self;
    }

    pub fn fromText(alloc: Allocator, path: []const u8, text: []const u8) !Buffer {
        var self = try Buffer.init(alloc);
        errdefer self.deinit();
        try self.setPath(path);
        try self.setText(text);
        self.dirty = false;
        self.saved_idx = self.idx;
        return self;
    }

    /// Open a file from disk: strips a UTF-8 BOM and detects CRLF.
    pub fn loadFile(alloc: Allocator, path: []const u8) !Buffer {
        const raw = try std.fs.cwd().readFileAlloc(alloc, path, max_file_bytes);
        defer alloc.free(raw);
        var text = raw;
        if (std.mem.startsWith(u8, text, "\xEF\xBB\xBF")) text = text[3..];
        var self = try Buffer.fromText(alloc, path, text);
        self.eol = lineEndingOf(text);
        self.dirty = false;
        return self;
    }

    pub fn deinit(self: *Buffer) void {
        for (self.lines.items) |*l| l.deinit();
        self.lines.deinit();
        for (self.states.items) |s| self.alloc.free(s);
        self.states.deinit();
        if (self.path.len > 0) self.alloc.free(self.path);
        self.* = undefined;
    }

    /// Replace the path (duplicating it). Pass `""` for an untitled buffer.
    pub fn setPath(self: *Buffer, path: []const u8) !void {
        const dup = try self.alloc.dupe(u8, path);
        if (self.path.len > 0) self.alloc.free(self.path);
        self.path = dup;
    }

    // -- queries ------------------------------------------------------------

    pub fn lineCount(self: *const Buffer) u32 {
        return @intCast(@max(self.lines.items.len, 1));
    }

    /// Line contents without the terminator.
    pub fn line(self: *const Buffer, n: u32) []const u8 {
        if (n >= self.lines.items.len) return "";
        return self.lines.items[n].items;
    }

    pub fn lineLen(self: *const Buffer, n: u32) u32 {
        return @intCast(self.line(n).len);
    }

    /// Whole document with `'\n'` terminators.
    pub fn textAlloc(self: *const Buffer, alloc: Allocator) ![]u8 {
        return self.textAllocWith(alloc, .lf);
    }

    /// Whole document with the buffer's current EOL style.
    pub fn textAllocEol(self: *const Buffer, alloc: Allocator) ![]u8 {
        return self.textAllocWith(alloc, self.eol);
    }

    fn textAllocWith(self: *const Buffer, alloc: Allocator, eol: Eol) ![]u8 {
        const sep = eol.seq();
        var total: usize = 0;
        for (self.lines.items, 0..) |l, i| {
            total += l.items.len;
            if (i + 1 < self.lines.items.len) total += sep.len;
        }
        var out = try alloc.alloc(u8, total);
        var at: usize = 0;
        for (self.lines.items, 0..) |l, i| {
            @memcpy(out[at .. at + l.items.len], l.items);
            at += l.items.len;
            if (i + 1 < self.lines.items.len) {
                @memcpy(out[at .. at + sep.len], sep);
                at += sep.len;
            }
        }
        return out;
    }

    pub fn stats(self: *const Buffer) Stats {
        var bytes: usize = 0;
        for (self.lines.items, 0..) |l, i| {
            bytes += l.items.len;
            if (i + 1 < self.lines.items.len) bytes += 1;
        }
        return .{ .lines = self.lineCount(), .bytes = bytes };
    }

    pub fn indentUnit(self: *const Buffer) u8 {
        _ = self;
        return indent_unit;
    }

    pub fn clamp(self: *const Buffer, pos: Pos) Pos {
        const last: u32 = self.lineCount() - 1;
        const ln = @min(pos.line, last);
        return .{ .line = ln, .col = @min(pos.col, self.lineLen(ln)) };
    }

    /// Byte offset of `pos` in the `'\n'`-joined document.
    pub fn offsetOf(self: *const Buffer, pos: Pos) usize {
        const p = self.clamp(pos);
        var off: usize = 0;
        var i: u32 = 0;
        while (i < p.line) : (i += 1) off += self.lines.items[i].items.len + 1;
        return off + p.col;
    }

    pub fn posFromOffset(self: *const Buffer, off: usize) Pos {
        var rem = off;
        var i: usize = 0;
        while (i < self.lines.items.len) : (i += 1) {
            const len = self.lines.items[i].items.len;
            if (rem <= len) return .{ .line = @intCast(i), .col = @intCast(rem) };
            rem -= len + 1;
        }
        const last = self.lines.items.len - 1;
        return .{ .line = @intCast(last), .col = @intCast(self.lines.items[last].items.len) };
    }

    pub fn isWordChar(ch: u8) bool {
        return std.ascii.isAlphanumeric(ch) or ch == '_';
    }

    /// Identifier-ish word touching `pos`. `text` borrows the line storage.
    pub fn wordAt(self: *const Buffer, pos: Pos) WordRange {
        const p = self.clamp(pos);
        const l = self.line(p.line);
        if (p.col < l.len and isWordChar(l[p.col])) {
            return self.expandWord(p.line, l, p.col);
        }
        // Sitting just after a word: the word before the caret wins (Ctrl+D
        // behaviour: pressing it repeatedly walks the identifiers).
        if (p.col > 0 and p.col <= l.len and isWordChar(l[p.col - 1])) {
            return self.expandWord(p.line, l, p.col - 1);
        }
        return .{ .start = p, .end = p, .text = l[p.col..p.col] };
    }

    fn expandWord(self: *const Buffer, line_no: u32, l: []const u8, at: u32) WordRange {
        _ = self;
        var s: u32 = at;
        while (s > 0 and isWordChar(l[s - 1])) s -= 1;
        var e: u32 = at;
        while (e < l.len and isWordChar(l[e])) e += 1;
        return .{
            .start = .{ .line = line_no, .col = s },
            .end = .{ .line = line_no, .col = e },
            .text = l[s..e],
        };
    }

    // -- mutation -----------------------------------------------------------

    /// Replace the whole document. History is reset (this is an external load,
    /// e.g. a reload or a formatter result). `dirty`/`path` stay untouched.
    /// Detects CRLF and strips `'\r'` from line ends.
    pub fn setText(self: *Buffer, text: []const u8) !void {
        self.eol = lineEndingOf(text);
        try self.setTextRaw(text);
        for (self.states.items) |s| self.alloc.free(s);
        self.states.clearRetainingCapacity();
        try self.states.append(try self.textAlloc(self.alloc));
        self.idx = 0;
        self.saved_idx = null;
        self.version +%= 1;
    }

    /// Rebuild the lines from `text` without touching history or `eol`.
    fn setTextRaw(self: *Buffer, text: []const u8) !void {
        for (self.lines.items) |*l| l.deinit();
        self.lines.clearRetainingCapacity();
        var start: usize = 0;
        var i: usize = 0;
        while (true) {
            if (i == text.len or text[i] == '\n') {
                var part = text[start..i];
                if (part.len > 0 and part[part.len - 1] == '\r') part = part[0 .. part.len - 1];
                var nl = std.ArrayList(u8).init(self.alloc);
                errdefer nl.deinit();
                try nl.appendSlice(part);
                try self.lines.append(nl);
                if (i == text.len) break;
                start = i + 1;
            }
            i += 1;
        }
        if (self.lines.items.len == 0) try self.lines.append(std.ArrayList(u8).init(self.alloc));
    }

    /// Insert `s` at `pos`, returning the position just after the insertion.
    /// `'\n'` inside `s` splits lines. One undo step.
    pub fn insertAt(self: *Buffer, pos: Pos, s: []const u8) !Pos {
        const p = try self.insertAtRaw(pos, s);
        try self.commit();
        return p;
    }

    /// Like `insertAt` but does not record an undo step (used for bulk edits
    /// that are committed by the caller).
    pub fn insertTextNoUndo(self: *Buffer, pos: Pos, s: []const u8) !Pos {
        const p = try self.insertAtRaw(pos, s);
        try self.refreshCurrentSnapshot();
        self.version +%= 1;
        self.dirty = true;
        return p;
    }

    fn insertAtRaw(self: *Buffer, pos: Pos, s: []const u8) !Pos {
        const at = self.clamp(pos);
        if (s.len == 0) return at;

        var line_no = at.line;
        var col = at.col;
        var start: usize = 0;
        var i: usize = 0;
        while (i <= s.len) : (i += 1) {
            if (i != s.len and s[i] != '\n') continue;
            var part = s[start..i];
            if (i != s.len and part.len > 0 and part[part.len - 1] == '\r') {
                part = part[0 .. part.len - 1];
            }
            if (i == s.len) {
                // Tail: plain insertion at the caret.
                try self.lines.items[line_no].insertSlice(col, part);
                col += @intCast(part.len);
                break;
            }
            // Newline: split the current line after `col`.
            const cur = &self.lines.items[line_no];
            const tail = try self.alloc.dupe(u8, cur.items[col..]);
            errdefer self.alloc.free(tail);
            try cur.replaceRange(col, cur.items.len - col, "");
            try cur.appendSlice(part);
            var next = std.ArrayList(u8).init(self.alloc);
            errdefer next.deinit();
            try next.appendSlice(tail);
            self.alloc.free(tail);
            try self.lines.insert(line_no + 1, next);
            line_no += 1;
            col = 0;
            start = i + 1;
        }
        return .{ .line = line_no, .col = col };
    }

    /// Delete `[from, to)`. Endpoints may be given in any order. One undo step.
    pub fn deleteRange(self: *Buffer, from: Pos, to: Pos) !void {
        if (!try self.deleteRangeRaw(from, to)) return;
        try self.commit();
    }

    /// Returns `false` when the range was empty (nothing changed).
    fn deleteRangeRaw(self: *Buffer, from: Pos, to: Pos) !bool {
        const pair = Pos.order(self.clamp(from), self.clamp(to));
        const a = pair[0];
        const b = pair[1];
        if (a.eql(b)) return false;
        if (a.line == b.line) {
            const cur = &self.lines.items[a.line];
            try cur.replaceRange(a.col, b.col - a.col, "");
            return true;
        }
        const tail = try self.alloc.dupe(u8, self.lines.items[b.line].items[b.col..]);
        defer self.alloc.free(tail);
        const cur = &self.lines.items[a.line];
        try cur.replaceRange(a.col, cur.items.len - a.col, "");
        try cur.appendSlice(tail);
        var k: u32 = 0;
        const covered = b.line - a.line;
        while (k < covered) : (k += 1) {
            var gone = self.lines.orderedRemove(a.line + 1);
            gone.deinit();
        }
        return true;
    }

    /// Replace every occurrence of `needle`. ASCII case folding when
    /// `case_sensitive` is false. The whole replacement is one undo step.
    pub fn replaceAll(self: *Buffer, needle: []const u8, repl: []const u8, case_sensitive: bool) !usize {
        if (needle.len == 0) return 0;
        const text = try self.textAlloc(self.alloc);
        defer self.alloc.free(text);
        var out = std.ArrayList(u8).init(self.alloc);
        defer out.deinit();
        var count: usize = 0;
        var i: usize = 0;
        while (i < text.len) {
            const fits = i + needle.len <= text.len;
            const hit = fits and (if (case_sensitive)
                std.mem.eql(u8, text[i .. i + needle.len], needle)
            else
                std.ascii.eqlIgnoreCase(text[i .. i + needle.len], needle));
            if (hit) {
                try out.appendSlice(repl);
                i += needle.len;
                count += 1;
            } else {
                try out.append(text[i]);
                i += 1;
            }
        }
        if (count == 0) return 0;
        try self.setTextRaw(out.items);
        try self.commit();
        return count;
    }

    /// Delete `[from, to)` **and** insert `s`, as a single undo step.
    pub fn replaceRange(self: *Buffer, from: Pos, to: Pos, s: []const u8) !Pos {
        _ = try self.deleteRangeRaw(from, to);
        const pair = Pos.order(self.clamp(from), self.clamp(to));
        const p = try self.insertAtRaw(pair[0], s);
        try self.commit();
        return p;
    }

    /// Apply several replacements as **one** undo step (multi-cursor edits).
    /// `edits` may be in any order; empty edits are dropped and the rest are
    /// applied back-to-front so earlier positions stay valid.
    pub fn applyEdits(self: *Buffer, edits: []const Edit) !void {
        var list = std.ArrayList(Edit).init(self.alloc);
        defer list.deinit();
        for (edits) |e| {
            const pair = Pos.order(self.clamp(e.from), self.clamp(e.to));
            if (pair[0].eql(pair[1]) and e.text.len == 0) continue;
            try list.append(.{ .from = pair[0], .to = pair[1], .text = e.text });
        }
        if (list.items.len == 0) return;
        std.mem.sort(Edit, list.items, {}, struct {
            fn lessThan(_: void, a: Edit, b: Edit) bool {
                // Descending document order.
                if (!a.from.eql(b.from)) return b.from.lt(a.from);
                return b.to.lt(a.to);
            }
        }.lessThan);
        var i: usize = 0;
        while (i < list.items.len) : (i += 1) {
            const e = list.items[i];
            _ = try self.deleteRangeRaw(e.from, e.to);
            _ = try self.insertAtRaw(e.from, e.text);
        }
        try self.commit();
    }

    // -- undo / redo --------------------------------------------------------

    pub fn canUndo(self: *const Buffer) bool {
        return self.idx > 0;
    }

    pub fn canRedo(self: *const Buffer) bool {
        return self.idx + 1 < self.states.items.len;
    }

    pub fn undoDepth(self: *const Buffer) usize {
        return self.idx;
    }

    pub fn redoDepth(self: *const Buffer) usize {
        return self.states.items.len - 1 - self.idx;
    }

    pub fn undo(self: *Buffer) bool {
        if (!self.canUndo()) return false;
        self.idx -= 1;
        self.restore() catch {
            self.idx += 1;
            return false;
        };
        return true;
    }

    pub fn redo(self: *Buffer) bool {
        if (!self.canRedo()) return false;
        self.idx += 1;
        self.restore() catch {
            self.idx -= 1;
            return false;
        };
        return true;
    }

    /// Re-baseline the current snapshot so later edits undo back to a state
    /// that contains the (unrecorded) non-undoable edits.
    fn refreshCurrentSnapshot(self: *Buffer) !void {
        const snap = try self.textAlloc(self.alloc);
        self.alloc.free(self.states.items[self.idx]);
        self.states.items[self.idx] = snap;
    }

    fn restore(self: *Buffer) !void {
        try self.setTextRaw(self.states.items[self.idx]);
        self.version +%= 1;
        self.refreshDirty();
    }

    /// Drop the redo tail, push the current content as a new snapshot and trim
    /// the history to the step/byte budget.
    fn commit(self: *Buffer) !void {
        while (self.states.items.len > self.idx + 1) {
            const gone = self.states.pop().?;
            self.alloc.free(gone);
        }
        if (self.saved_idx) |s| {
            if (s > self.idx) self.saved_idx = null;
        }
        const snap = try self.textAlloc(self.alloc);
        errdefer self.alloc.free(snap);
        try self.states.append(snap);
        self.idx = self.states.items.len - 1;
        self.trimHistory();
        self.version +%= 1;
        self.refreshDirty();
    }

    fn trimHistory(self: *Buffer) void {
        while (self.states.items.len > max_undo_steps + 1 and
            (self.states.items.len > 2 or self.totalSnapshotBytes() > max_undo_bytes))
        {
            const oldest = self.states.orderedRemove(0);
            self.alloc.free(oldest);
            self.idx -= 1;
            if (self.saved_idx) |s| self.saved_idx = if (s == 0) null else s - 1;
        }
        while (self.totalSnapshotBytes() > max_undo_bytes and self.states.items.len > 2) {
            const oldest = self.states.orderedRemove(0);
            self.alloc.free(oldest);
            self.idx -= 1;
            if (self.saved_idx) |s| self.saved_idx = if (s == 0) null else s - 1;
        }
    }

    fn totalSnapshotBytes(self: *const Buffer) usize {
        var n: usize = 0;
        for (self.states.items) |s| n += s.len;
        return n;
    }

    fn refreshDirty(self: *Buffer) void {
        self.dirty = if (self.saved_idx) |s| s != self.idx else true;
    }

    // -- persistence --------------------------------------------------------

    pub fn saveFile(self: *Buffer) !void {
        if (self.path.len == 0) return error.NoPath;
        const bytes = try self.textAllocEol(self.alloc);
        defer self.alloc.free(bytes);
        // Atomic: unique temp file in the same directory, then rename.
        var af = try std.fs.cwd().atomicFile(self.path, .{});
        defer af.deinit();
        try af.file.writeAll(bytes);
        try af.finish();
        self.dirty = false;
        self.saved_idx = self.idx;
    }

    /// EOL style used by `text` (`crlf` when any `\r\n` is present).
    pub fn lineEndingOf(text: []const u8) Eol {
        if (std.mem.indexOf(u8, text, "\r\n") != null) return .crlf;
        return .lf;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn expectLine(b: *const Buffer, n: u32, want: []const u8) !void {
    try testing.expectEqualStrings(want, b.line(n));
}

test "fromText splits lines and rejoins them" {
    var b = try Buffer.fromText(testing.allocator, "", "a\nbb\n\nccc");
    defer b.deinit();
    try testing.expectEqual(@as(u32, 4), b.lineCount());
    try expectLine(&b, 0, "a");
    try expectLine(&b, 1, "bb");
    try expectLine(&b, 2, "");
    try expectLine(&b, 3, "ccc");
    const t = try b.textAlloc(testing.allocator);
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("a\nbb\n\nccc", t);
    try testing.expect(!b.dirty);
    try testing.expect(!b.canUndo());
    const st = b.stats();
    try testing.expectEqual(@as(u32, 4), st.lines);
    try testing.expectEqual(@as(usize, 9), st.bytes);
}

test "insertAt within a line and at end of document" {
    var b = try Buffer.fromText(testing.allocator, "", "hello world");
    defer b.deinit();
    const p = try b.insertAt(.{ .line = 0, .col = 5 }, ",");
    try testing.expect(p.eql(.{ .line = 0, .col = 6 }));
    try expectLine(&b, 0, "hello, world");
    try testing.expect(b.dirty);
    const q = try b.insertAt(.{ .line = 0, .col = 99 }, "!");
    try testing.expect(q.eql(.{ .line = 0, .col = 13 }));
    try expectLine(&b, 0, "hello, world!");
}

test "insertAt with newlines splits and returns the tail position" {
    var b = try Buffer.fromText(testing.allocator, "", "ac");
    defer b.deinit();
    const p = try b.insertAt(.{ .line = 0, .col = 1 }, "1\n2\r\n3");
    try testing.expectEqual(@as(u32, 3), b.lineCount());
    try expectLine(&b, 0, "a1");
    try expectLine(&b, 1, "2");
    try expectLine(&b, 2, "3c");
    try testing.expect(p.eql(.{ .line = 2, .col = 1 }));
}

test "deleteRange within one line" {
    var b = try Buffer.fromText(testing.allocator, "", "abcdef");
    defer b.deinit();
    try b.deleteRange(.{ .line = 0, .col = 1 }, .{ .line = 0, .col = 4 });
    try expectLine(&b, 0, "aef");
    // Reversed endpoints are normalised.
    try b.deleteRange(.{ .line = 0, .col = 3 }, .{ .line = 0, .col = 1 });
    try expectLine(&b, 0, "a");
    // Empty range is a no-op and records no undo step.
    const before = b.version;
    try b.deleteRange(.{ .line = 0, .col = 1 }, .{ .line = 0, .col = 1 });
    try testing.expectEqual(before, b.version);
}

test "deleteRange across lines joins them" {
    var b = try Buffer.fromText(testing.allocator, "", "one\ntwo\nthree\nfour");
    defer b.deinit();
    try b.deleteRange(.{ .line = 0, .col = 1 }, .{ .line = 2, .col = 3 });
    try testing.expectEqual(@as(u32, 2), b.lineCount());
    // "one"[0..1] + "three"[3..] = "o" + "ee"
    try expectLine(&b, 0, "oee");
    try expectLine(&b, 1, "four");
    try b.deleteRange(.{ .line = 0, .col = 2 }, .{ .line = 1, .col = 1 });
    try testing.expectEqual(@as(u32, 1), b.lineCount());
    try expectLine(&b, 0, "oeour");
}

test "clamp keeps stale positions inside the buffer" {
    var b = try Buffer.fromText(testing.allocator, "", "ab\ncdef");
    defer b.deinit();
    try testing.expect(b.clamp(.{ .line = 9, .col = 9 }).eql(.{ .line = 1, .col = 4 }));
    try testing.expect(b.clamp(.{ .line = 0, .col = 7 }).eql(.{ .line = 0, .col = 2 }));
    try testing.expect(b.clamp(.{ .line = 0, .col = 0 }).eql(.{ .line = 0, .col = 0 }));
    // Inserting at a clamped position must not panic.
    _ = try b.insertAt(.{ .line = 42, .col = 42 }, "Z");
    try expectLine(&b, 1, "cdefZ");
}

test "offsetOf and posFromOffset are inverse" {
    var b = try Buffer.fromText(testing.allocator, "", "aaa\nbb\nc");
    defer b.deinit();
    try testing.expectEqual(@as(usize, 0), b.offsetOf(.{ .line = 0, .col = 0 }));
    try testing.expectEqual(@as(usize, 3), b.offsetOf(.{ .line = 0, .col = 3 }));
    try testing.expectEqual(@as(usize, 4), b.offsetOf(.{ .line = 1, .col = 0 }));
    try testing.expectEqual(@as(usize, 8), b.offsetOf(.{ .line = 2, .col = 1 }));
    var off: usize = 0;
    while (off <= 8) : (off += 1) {
        const p = b.posFromOffset(off);
        try testing.expectEqual(off, b.offsetOf(p));
    }
    // Past the end clamps to the last line's end.
    try testing.expect(b.posFromOffset(999).eql(.{ .line = 2, .col = 1 }));
}

test "wordAt selects identifiers and is empty elsewhere" {
    var b = try Buffer.fromText(testing.allocator, "", "let foo_bar = 42;\nnext");
    defer b.deinit();
    const w = b.wordAt(.{ .line = 0, .col = 5 });
    try testing.expectEqualStrings("foo_bar", w.text);
    try testing.expect(w.start.eql(.{ .line = 0, .col = 4 }));
    try testing.expect(w.end.eql(.{ .line = 0, .col = 11 }));
    // Caret right after the word still resolves the same word.
    const w2 = b.wordAt(.{ .line = 0, .col = 11 });
    try testing.expectEqualStrings("foo_bar", w2.text);
    // On whitespace: empty.
    const w3 = b.wordAt(.{ .line = 0, .col = 13 });
    try testing.expect(w3.isEmpty());
    try testing.expect(w3.start.eql(.{ .line = 0, .col = 13 }));
    // Digits are word characters.
    const w4 = b.wordAt(.{ .line = 0, .col = 14 });
    try testing.expectEqualStrings("42", w4.text);
    // Out of range positions clamp.
    const w5 = b.wordAt(.{ .line = 99, .col = 99 });
    try testing.expectEqualStrings("next", w5.text);
}

test "undo and redo walk snapshots and track dirty" {
    var b = try Buffer.fromText(testing.allocator, "", "abc");
    defer b.deinit();
    try testing.expect(!b.canUndo() and !b.canRedo());
    _ = try b.insertAt(.{ .line = 0, .col = 3 }, "d");
    _ = try b.insertAt(.{ .line = 0, .col = 4 }, "e");
    try expectLine(&b, 0, "abcde");
    try testing.expect(b.canUndo());
    try testing.expect(b.dirty);
    try testing.expectEqual(@as(usize, 2), b.undoDepth());

    try testing.expect(b.undo());
    try expectLine(&b, 0, "abcd");
    try testing.expect(b.undo());
    try expectLine(&b, 0, "abc");
    try testing.expect(!b.canUndo());
    // Back at the snapshot taken on load: no longer dirty.
    try testing.expect(!b.dirty);
    try testing.expect(!b.undo());

    try testing.expect(b.redo());
    try expectLine(&b, 0, "abcd");
    try testing.expect(b.redo());
    try expectLine(&b, 0, "abcde");
    try testing.expect(!b.redo());
    try testing.expect(b.dirty);

    // A new edit after undo drops the redo tail.
    try testing.expect(b.undo());
    _ = try b.insertAt(.{ .line = 0, .col = 4 }, "X");
    try testing.expect(!b.canRedo());
    try expectLine(&b, 0, "abcdX");
}

test "undo history is capped at 200 steps" {
    var b = try Buffer.fromText(testing.allocator, "", "");
    defer b.deinit();
    var i: usize = 0;
    while (i < 250) : (i += 1) {
        _ = try b.insertAt(.{ .line = 0, .col = @intCast(i) }, "a");
    }
    try testing.expectEqual(@as(usize, 250), b.line(0).len);
    try testing.expectEqual(max_undo_steps, b.undoDepth());
    var undone: usize = 0;
    while (b.undo()) undone += 1;
    try testing.expectEqual(max_undo_steps, undone);
    // 250 inserts happened, 200 were undone: 50 characters remain.
    try testing.expectEqual(@as(usize, 50), b.line(0).len);
    try testing.expectEqual(@as(usize, max_undo_steps), b.redoDepth());
}

test "insertTextNoUndo does not add a snapshot" {
    var b = try Buffer.fromText(testing.allocator, "", "x");
    defer b.deinit();
    _ = try b.insertTextNoUndo(.{ .line = 0, .col = 1 }, "yz");
    try expectLine(&b, 0, "xyz");
    try testing.expect(!b.canUndo());
    try testing.expect(b.dirty);
    try testing.expect(b.version > 1);
    // A later normal edit only undoes that edit.
    _ = try b.insertAt(.{ .line = 0, .col = 3 }, "!");
    try testing.expect(b.undo());
    try expectLine(&b, 0, "xyz");
    try testing.expect(!b.canUndo());
}

test "replaceAll counts hits, honours case and is one undo step" {
    var b = try Buffer.fromText(testing.allocator, "", "Foo foo\nfood");
    defer b.deinit();
    try testing.expectEqual(@as(usize, 0), try b.replaceAll("", "x", true));
    try testing.expectEqual(@as(usize, 0), try b.replaceAll("zzz", "x", true));
    try testing.expectEqual(@as(usize, 2), try b.replaceAll("foo", "bar", true));
    try expectLine(&b, 0, "Foo bar");
    try expectLine(&b, 1, "bard");
    try testing.expect(b.undo());
    try expectLine(&b, 0, "Foo foo");
    try expectLine(&b, 1, "food");
    // Case-insensitive also hits the capitalised one.
    try testing.expectEqual(@as(usize, 3), try b.replaceAll("FOO", "x", false));
    try expectLine(&b, 0, "x x");
    try expectLine(&b, 1, "xd");
    // A needle may span the line break.
    try testing.expectEqual(@as(usize, 1), try b.replaceAll("x\nx", "y", true));
    try expectLine(&b, 0, "x yd");
}

test "loadFile strips BOM, detects CRLF and saveFile round-trips" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = try tmp.dir.realpath(".", &path_buf);
    const path = try std.fs.path.join(testing.allocator, &.{ dir_path, "crlf.z" });
    defer testing.allocator.free(path);

    try tmp.dir.writeFile(.{ .sub_path = "crlf.z", .data = "\xEF\xBB\xBFfn main() {\r\n    let a = 1;\r\n}\r\n" });

    var b = try Buffer.loadFile(testing.allocator, path);
    defer b.deinit();
    try testing.expectEqual(Eol.crlf, b.eol);
    try testing.expectEqual(@as(u32, 4), b.lineCount());
    try expectLine(&b, 0, "fn main() {");
    try expectLine(&b, 1, "    let a = 1;");
    try expectLine(&b, 3, "");
    try testing.expect(!b.dirty);

    // Edit, save: original EOL style and no BOM, and the temp file is gone.
    _ = try b.insertAt(.{ .line = 1, .col = 15 }, "");
    _ = try b.insertAt(.{ .line = 3, .col = 0 }, "// done");
    try testing.expect(b.dirty);
    try b.saveFile();
    try testing.expect(!b.dirty);

    const written = try tmp.dir.readFileAlloc(testing.allocator, "crlf.z", 4096);
    defer testing.allocator.free(written);
    try testing.expectEqualStrings("fn main() {\r\n    let a = 1;\r\n}\r\n// done", written);

    // No stray temp files left behind next to the target.
    var iterable = try tmp.dir.openDir(".", .{ .iterate = true });
    defer iterable.close();
    var it = iterable.iterate();
    var files: usize = 0;
    while (try it.next()) |_| files += 1;
    try testing.expectEqual(@as(usize, 1), files);
}

test "lineEndingOf and lf files keep LF" {
    try testing.expectEqual(Eol.lf, Buffer.lineEndingOf("a\nb"));
    try testing.expectEqual(Eol.crlf, Buffer.lineEndingOf("a\r\nb"));
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = try tmp.dir.realpath(".", &path_buf);
    const path = try std.fs.path.join(testing.allocator, &.{ dir_path, "lf.z" });
    defer testing.allocator.free(path);
    try tmp.dir.writeFile(.{ .sub_path = "lf.z", .data = "one\ntwo\n" });
    var b = try Buffer.loadFile(testing.allocator, path);
    defer b.deinit();
    try testing.expectEqual(Eol.lf, b.eol);
    _ = try b.insertAt(.{ .line = 1, .col = 3 }, "!");
    try b.saveFile();
    const written = try tmp.dir.readFileAlloc(testing.allocator, "lf.z", 4096);
    defer testing.allocator.free(written);
    try testing.expectEqualStrings("one\ntwo!\n", written);
    try testing.expect(std.mem.indexOf(u8, written, "\r") == null);
}

test "saveFile without a path errors" {
    var b = try Buffer.init(testing.allocator);
    defer b.deinit();
    try testing.expectError(error.NoPath, b.saveFile());
}

test "surviving a dropped line: undo restores multi-line state" {
    var b = try Buffer.fromText(testing.allocator, "", "a\nb\nc");
    defer b.deinit();
    const t = try b.textAlloc(testing.allocator);
    defer testing.allocator.free(t);
    try b.deleteRange(.{ .line = 0, .col = 0 }, .{ .line = 2, .col = 1 });
    try testing.expectEqual(@as(u32, 1), b.lineCount());
    try testing.expect(b.undo());
    try testing.expectEqual(@as(u32, 3), b.lineCount());
    const t2 = try b.textAlloc(testing.allocator);
    defer testing.allocator.free(t2);
    try testing.expectEqualStrings(t, t2);

    // setText resets history and switches EOL.
    try b.setText("x\r\ny");
    try testing.expectEqual(Eol.crlf, b.eol);
    try testing.expect(!b.canUndo());
    try testing.expectEqual(@as(u32, 2), b.lineCount());
    try expectLine(&b, 0, "x");
    try expectLine(&b, 1, "y");
}

test "applyEdits replaces several ranges as one undo step" {
    var b = try Buffer.fromText(testing.allocator, "", "aaa\nbbb\nccc");
    defer b.deinit();
    try b.applyEdits(&.{
        .{ .from = .{ .line = 2, .col = 0 }, .to = .{ .line = 2, .col = 3 }, .text = "Z" },
        .{ .from = .{ .line = 0, .col = 1 }, .to = .{ .line = 0, .col = 2 }, .text = "XY" },
    });
    try expectLine(&b, 0, "aXYa");
    try expectLine(&b, 1, "bbb");
    try expectLine(&b, 2, "Z");
    try testing.expectEqual(@as(usize, 1), b.undoDepth());
    try testing.expect(b.undo());
    try expectLine(&b, 0, "aaa");
    try expectLine(&b, 2, "ccc");
    try testing.expect(!b.canUndo());
    // Empty edit list is a no-op and records nothing.
    try b.applyEdits(&.{});
    try testing.expect(!b.canUndo());
}

test "utf8 columns are byte columns and never split clamping" {
    var b = try Buffer.fromText(testing.allocator, "", "héllo\nnaïve");
    defer b.deinit();
    // 'é' is two bytes: the line is 6 bytes long.
    try testing.expectEqual(@as(u32, 6), b.lineLen(0));
    try testing.expectEqual(@as(u32, 2), b.line(0)[1..3].len);
    try testing.expect(b.clamp(.{ .line = 0, .col = 99 }).col == 6);
    try testing.expectEqual(@as(usize, 7), b.offsetOf(.{ .line = 1, .col = 0 }));
    const t = try b.textAlloc(testing.allocator);
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("héllo\nnaïve", t);
}
