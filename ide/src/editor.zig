//! IDE editor view — cursors, selections, key bindings, and all editor drawing.
//!
//! The editor owns **only view/selection state**; the document lives in
//! `buffer.zig`. Language data (syntax spans, diagnostics, folds, completions,
//! hover) arrives as borrowed `lang.*` slices; this module never imports a
//! parser, never touches the filesystem and never allocates while drawing
//! (only a small reusable span scratch list, capped at the visible rows).
//!
//! ## Key encoding
//!
//! `platform.Event.text` carries plain (modifier-free, IME-resolved) input and
//! goes straight to the insertion path. Anything with Ctrl/Alt down arrives as
//! `platform.Event.key_char` (`CharEvent.ch` + `mods`, Shift preserved), so
//! Ctrl+Z and Ctrl+Shift+Z are distinct. Bindings:
//!
//! | keys | action |
//! |---|---|
//! | Ctrl+A / C / X / V | select all, copy, cut, paste (via `Action`) |
//! | Ctrl+Z, Ctrl+Shift+Z, Ctrl+Y | undo / redo / redo |
//! | Ctrl+D | select next occurrence (multi-cursor) |
//! | Ctrl+/ (or Ctrl+\\) | toggle `// ` line comments |
//! | Ctrl+Shift+K | delete line(s) |
//! | Ctrl+F / Ctrl+G / Ctrl+N | find bar / find next |
//! | Ctrl+S / Ctrl+W | save / close |
//! | Ctrl+Space, Ctrl+Shift+Space | request completion / hover |
//! | Ctrl+Shift+F | request format |
//! | Alt+Up/Down, Shift+Alt+Down | move lines / duplicate line |
//! | Tab / Shift+Tab, Home / End, Ctrl+Home / End | indent + navigation |
//!
//! Every buffer-mutating command is also a public method (`toggleComment`,
//! `deleteLines`, `moveLinesUp`, …) so menus and the command palette never need
//! to synthesise key events.
//!
//! ## Undo
//!
//! Ctrl+Z / Ctrl+Y act on the `*Buffer` *inside* the editor (so cursor
//! positions can be clamped) and the event returns `.changed`. Callers must not
//! undo again for that action; `Action.undo`/`Action.redo` are for menus that
//! call `editor.undo(buf)` / `editor.redo(buf)` explicitly.
//!
//! OWNER: editor (`ide-editor`). Contract: `docs/ide-architecture.md` §4.

const std = @import("std");
const gfx = @import("gfx.zig");
const font = @import("font.zig");
const theme_mod = @import("theme.zig");
const platform = @import("platform.zig");
const buffer_mod = @import("buffer.zig");
const lang = @import("langsrv").lang;

pub const Pos = buffer_mod.Pos;
pub const Cursor = buffer_mod.Cursor;
pub const Buffer = buffer_mod.Buffer;
pub const Edit = buffer_mod.Edit;
pub const Eol = buffer_mod.Eol;

pub const Options = struct {
    font_scale: u8 = 1,
    show_line_numbers: bool = true,
    tab_width: u8 = 4,
};

pub const Action = union(enum) {
    none,
    /// Content changed → the app re-analyzes and marks the tab dirty.
    changed,
    save,
    close,
    undo,
    redo,
    request_completion,
    request_hover,
    request_definition,
    request_format,
    request_find,
    find_next,
    find_prev,
    copy,
    cut,
    paste,
    escape,
};

/// One plain-text search hit (0-based line, byte column, byte length).
pub const Hit = struct {
    line: u32,
    col: u32,
    len: u32,
};

/// Maximum number of hits kept by the in-file finder.
pub const max_find_hits: usize = 20_000;

/// Plain-text find state. `use_regex` is accepted for UI parity but **not**
/// implemented — the finder is literal-substring only.
pub const FindState = struct {
    alloc: std.mem.Allocator,
    query: std.ArrayList(u8),
    case_sensitive: bool = false,
    use_regex: bool = false,
    /// Index into `hits` of the current hit.
    active: usize = 0,
    hits: std.ArrayList(Hit),
    /// Whether `active` has been moved to by findNext/findPrev since the last
    /// `updateSearch` (so the first Next picks hit 0).
    applied: bool = false,

    pub fn init(alloc: std.mem.Allocator) FindState {
        return .{
            .alloc = alloc,
            .query = std.ArrayList(u8).init(alloc),
            .hits = std.ArrayList(Hit).init(alloc),
        };
    }

    pub fn deinit(self: *FindState) void {
        self.query.deinit();
        self.hits.deinit();
        self.* = undefined;
    }

    pub fn setQuery(self: *FindState, q: []const u8) !void {
        self.query.clearRetainingCapacity();
        try self.query.appendSlice(q);
        self.active = 0;
        self.applied = false;
    }

    pub fn clear(self: *FindState) void {
        self.query.clearRetainingCapacity();
        self.hits.clearRetainingCapacity();
        self.active = 0;
        self.applied = false;
    }

    pub fn querySlice(self: *const FindState) []const u8 {
        return self.query.items;
    }
};

pub const ViewState = struct {
    /// Topmost visible document line.
    first_line: i32 = 0,
    /// Horizontal scroll in pixels.
    hscroll: i32 = 0,
};

pub const Completions = struct {
    /// Borrowed from the caller's arena (app owns it).
    items: []const lang.Completion = &.{},
    replace_from: Pos = .{},
    sel: usize = 0,
    open: bool = false,
    max_rows: usize = 10,
};

pub const Hover = struct {
    /// Borrowed; `""` closes the popup.
    text: []const u8 = "",
    at: Pos = .{},
    open: bool = false,
};

/// A pre-slotted syntax span belonging to a visible line.
const Span = struct {
    line: u32,
    col: u32,
    len: u32,
    /// `lang.TokenKind` as `u8`, for `theme.Theme.synColor`.
    kind: u8,
};

/// Per-line horizontal shift produced by a line-level edit.
const Delta = struct { line: u32, delta: i32 };

const FoldSpan = struct { start: u32, end: u32 };

const EditPlan = struct {
    edits: std.ArrayList(Edit),
    cursors: std.ArrayList(Cursor),

    fn init(alloc: std.mem.Allocator) EditPlan {
        return .{
            .edits = std.ArrayList(Edit).init(alloc),
            .cursors = std.ArrayList(Cursor).init(alloc),
        };
    }

    fn deinit(self: *EditPlan) void {
        self.edits.deinit();
        self.cursors.deinit();
    }

    fn add(self: *EditPlan, e: Edit, c: Cursor) !void {
        try self.edits.append(e);
        try self.cursors.append(c);
    }
};

pub const Editor = struct {
    alloc: std.mem.Allocator,
    opts: Options,
    /// `cursors[0]` is the primary cursor (what `cursor()` reports).
    cursors: std.ArrayList(Cursor),
    view: ViewState = .{},
    find: FindState,
    comp: Completions = .{},
    hover: Hover = .{},
    focused: bool = true,
    dragging: bool = false,
    /// Fold ranges from the language service (refreshed on every draw).
    fold_spans: std.ArrayList(FoldSpan) = undefined,
    /// Fold *start* lines the user collapsed.
    folded: std.ArrayList(u32) = undefined,
    /// Geometry of the last `draw` call (needed for mouse mapping / paging).
    area: gfx.Rect = gfx.Rect.init(0, 0, 0, 0),
    gutter: gfx.Rect = gfx.Rect.init(0, 0, 0, 0),
    text_area: gfx.Rect = gfx.Rect.init(0, 0, 0, 0),
    line_h: i32 = 11,
    char_w: i32 = 6,
    rows: i32 = 1,
    /// Sticky column (in bytes) for up/down movement.
    goal_col: ?u32 = null,
    span_scratch: std.ArrayList(Span),

    // -- lifecycle ----------------------------------------------------------

    pub fn init(alloc: std.mem.Allocator) !Editor {
        var self = Editor{
            .alloc = alloc,
            .opts = .{},
            .cursors = std.ArrayList(Cursor).init(alloc),
            .find = FindState.init(alloc),
            .span_scratch = std.ArrayList(Span).init(alloc),
            .fold_spans = std.ArrayList(FoldSpan).init(alloc),
            .folded = std.ArrayList(u32).init(alloc),
        };
        errdefer self.deinit();
        try self.cursors.append(.{ .head = .{}, .anchor = null });
        self.updateMetrics();
        return self;
    }

    pub fn deinit(self: *Editor) void {
        self.cursors.deinit();
        self.find.deinit();
        self.span_scratch.deinit();
        self.fold_spans.deinit();
        self.folded.deinit();
        self.* = undefined;
    }

    fn updateMetrics(self: *Editor) void {
        const s = self.opts.font_scale;
        self.char_w = font.advance(s, false);
        self.line_h = font.glyphHeight(s) + @as(i32, s) + 2;
    }

    /// Is `line` the start of a foldable region?
    pub fn isFoldStart(self: *const Editor, line: u32) bool {
        for (self.fold_spans.items) |sp| {
            if (sp.start == line) return true;
        }
        return false;
    }

    pub fn isFolded(self: *const Editor, line: u32) bool {
        for (self.folded.items) |l| {
            if (l == line) return true;
        }
        return false;
    }

    /// Hidden because an enclosing fold (started earlier) is collapsed.
    fn hidden(self: *const Editor, line: u32) bool {
        for (self.fold_spans.items) |sp| {
            if (line > sp.start and line <= sp.end and self.isFolded(sp.start)) return true;
        }
        return false;
    }

    /// Fold range that starts at `line`, if any.
    pub fn foldEndAt(self: *const Editor, line: u32) ?u32 {
        for (self.fold_spans.items) |sp| {
            if (sp.start == line) return sp.end;
        }
        return null;
    }

    /// Import foldable ranges from the language service (idempotent).
    pub fn refreshFolds(self: *Editor, an: ?*const lang.Analysis) void {
        self.fold_spans.clearRetainingCapacity();
        if (an) |analysis| {
            for (analysis.folds) |f| {
                if (f.end_line > f.start_line) {
                    self.fold_spans.append(.{ .start = f.start_line, .end = f.end_line }) catch break;
                }
            }
        }
    }

    /// Collapse/expand the region starting at `line`. Returns true on change.
    pub fn toggleFold(self: *Editor, line: u32) bool {
        if (!self.isFoldStart(line)) return false;
        for (self.folded.items, 0..) |l, i| {
            if (l == line) {
                _ = self.folded.orderedRemove(i);
                // Move the caret out of a region that just became visible.
                return true;
            }
        }
        self.folded.append(line) catch return false;
        // Any caret inside the collapsed region jumps to its header line.
        for (self.cursors.items) |*cur| {
            if (cur.head.line > line) cur.head = .{ .line = line, .col = 0 };
            if (cur.anchor) |a| {
                if (a.line > line) cur.anchor = .{ .line = line, .col = 0 };
            }
        }
        return true;
    }

    pub fn foldAll(self: *Editor) void {
        self.folded.clearRetainingCapacity();
        for (self.fold_spans.items) |sp| self.folded.append(sp.start) catch {};
    }

    pub fn unfoldAll(self: *Editor) void {
        self.folded.clearRetainingCapacity();
    }

    pub fn foldsCollapsed(self: *const Editor) usize {
        return self.folded.items.len;
    }

    /// Next document line that is actually drawn when moving down from `line`.
    fn nextVisible(self: *const Editor, buf: *const Buffer, line: u32) u32 {
        const total = buf.lineCount();
        var l = line;
        while (l + 1 < total) {
            l += 1;
            if (!self.hidden(l)) return l;
        }
        return line;
    }

    /// Previous drawn line when moving up from `line`.
    fn prevVisible(self: *const Editor, line: u32) u32 {
        var l = line;
        while (l > 0) {
            l -= 1;
            if (!self.hidden(l)) return l;
        }
        return line;
    }

    pub fn setOptions(self: *Editor, opts: Options) void {
        self.opts = opts;
        self.updateMetrics();
    }

    pub fn setFocused(self: *Editor, v: bool) void {
        self.focused = v;
    }

    pub fn setBuffer(self: *Editor, buf: *Buffer) void {
        _ = buf;
        self.ensurePrimary();
        self.cursors.items.len = 1;
        self.cursors.items[0] = .{ .head = .{}, .anchor = null };
        self.view = .{};
        self.comp = .{};
        self.hover = .{};
        self.goal_col = null;
    }

    // -- cursor access ------------------------------------------------------

    fn ensurePrimary(self: *Editor) void {
        if (self.cursors.items.len == 0) {
            self.cursors.append(.{ .head = .{}, .anchor = null }) catch {};
        }
    }

    pub fn cursor(self: *const Editor) Pos {
        if (self.cursors.items.len == 0) return .{};
        return self.cursors.items[0].head;
    }

    pub fn primaryCursor(self: *const Editor) Cursor {
        if (self.cursors.items.len == 0) return .{ .head = .{}, .anchor = null };
        return self.cursors.items[0];
    }

    pub fn cursorCount(self: *const Editor) usize {
        return self.cursors.items.len;
    }

    pub fn cursorAt(self: *const Editor, i: usize) Cursor {
        if (i >= self.cursors.items.len) return .{ .head = .{}, .anchor = null };
        return self.cursors.items[i];
    }

    pub fn setCursor(self: *Editor, buf: *const Buffer, pos: Pos) void {
        const p = buf.clamp(pos);
        self.ensurePrimary();
        self.cursors.items.len = 1;
        self.cursors.items[0] = .{ .head = p, .anchor = null };
        self.goal_col = null;
        self.revealPos(buf, p);
    }

    /// Add a caret (optionally with a selection). Becomes the primary cursor.
    pub fn addCursorAt(self: *Editor, buf: *const Buffer, pos: Pos, anchor: ?Pos) void {
        const p = buf.clamp(pos);
        const a: ?Pos = if (anchor) |x| buf.clamp(x) else null;
        for (self.cursors.items) |e| {
            const same_head = e.head.eql(p);
            const same_anchor = (e.anchor == null and a == null) or
                (e.anchor != null and a != null and e.anchor.?.eql(a.?));
            if (same_head and same_anchor) return;
        }
        self.cursors.insert(0, .{ .head = p, .anchor = a }) catch {};
        self.revealPos(buf, p);
    }

    pub fn clearExtraCursors(self: *Editor) void {
        self.ensurePrimary();
        self.cursors.items.len = 1;
    }

    pub fn selectAll(self: *Editor, buf: *const Buffer) void {
        self.ensurePrimary();
        const last: u32 = buf.lineCount() - 1;
        self.cursors.items.len = 1;
        self.cursors.items[0] = .{
            .head = .{ .line = last, .col = buf.lineLen(last) },
            .anchor = .{ .line = 0, .col = 0 },
        };
        self.goal_col = null;
    }

    /// Selected text of the primary cursor (allocated), or `null`.
    pub fn selectedText(self: *Editor, buf: *const Buffer, alloc: std.mem.Allocator) !?[]u8 {
        const r = self.primaryCursor().range() orelse return null;
        return try sliceDoc(alloc, buf, r[0], r[1]);
    }

    /// Selected text of every cursor joined by `'\n'` (multi-cursor copy).
    pub fn selectedTextAll(self: *Editor, buf: *const Buffer, alloc: std.mem.Allocator) !?[]u8 {
        var out = std.ArrayList(u8).init(alloc);
        errdefer out.deinit();
        var any = false;
        for (self.cursors.items) |cur| {
            const r = cur.range() orelse continue;
            if (any) try out.append('\n');
            const part = try sliceDoc(alloc, buf, r[0], r[1]);
            defer alloc.free(part);
            try out.appendSlice(part);
            any = true;
        }
        if (!any) {
            out.deinit();
            return null;
        }
        return try out.toOwnedSlice();
    }

    pub fn findState(self: *Editor) *FindState {
        return &self.find;
    }

    pub fn completions(self: *Editor) *Completions {
        return &self.comp;
    }

    pub fn hoverState(self: *Editor) *Hover {
        return &self.hover;
    }

    // -- scrolling ----------------------------------------------------------

    pub fn visibleRows(self: *const Editor, area_h: i32) i32 {
        return @max(1, @divTrunc(area_h, @max(self.line_h, 1)));
    }

    pub fn scrollBy(self: *Editor, buf: *const Buffer, lines: i32) void {
        const total: i32 = @intCast(buf.lineCount());
        const max_first = @max(0, total - @max(self.rows, 1));
        self.view.first_line = std.math.clamp(self.view.first_line + lines, 0, max_first);
    }

    pub fn scrollToLine(self: *Editor, buf: *const Buffer, line: i32) void {
        const total: i32 = @intCast(buf.lineCount());
        const max_first = @max(0, total - @max(self.rows, 1));
        self.view.first_line = std.math.clamp(line, 0, max_first);
    }

    pub fn revealPos(self: *Editor, buf: *const Buffer, pos: Pos) void {
        const p = buf.clamp(pos);
        const rows = @max(self.rows, 1);
        var first = self.view.first_line;
        const ln: i32 = @intCast(p.line);
        if (ln < first) first = ln;
        if (ln >= first + rows) first = ln - rows + 1;
        self.view.first_line = @max(0, first);

        if (!self.text_area.isEmpty()) {
            const x = self.colToX(buf.line(p.line), p.col);
            const vis_w = self.text_area.w;
            const margin = self.char_w * 2;
            if (x - self.view.hscroll > vis_w - margin) {
                self.view.hscroll = @max(0, x - vis_w + self.char_w * 4);
            } else if (x < self.view.hscroll) {
                self.view.hscroll = @max(0, x - margin);
            }
        }
    }

    fn revealPrimary(self: *Editor, buf: *const Buffer) void {
        self.revealPos(buf, self.cursor());
    }

    // -- measurement --------------------------------------------------------

    fn colToX(self: *const Editor, line: []const u8, col: u32) i32 {
        const c = @min(col, line.len);
        return runeCount(line[0..c]) * self.char_w;
    }

    fn runeW(self: *const Editor, s: []const u8) i32 {
        return runeCount(s) * self.char_w;
    }

    fn xToCol(self: *const Editor, line: []const u8, rel: i32) u32 {
        if (rel <= 0) return 0;
        var i: usize = 0;
        var x: i32 = 0;
        while (i < line.len) {
            if (x + @divTrunc(self.char_w, 2) >= rel) return @intCast(i);
            const l = std.unicode.utf8ByteSequenceLength(line[i]) catch 1;
            i += @min(l, line.len - i);
            x += self.char_w;
        }
        return @intCast(line.len);
    }

    pub fn posFromPoint(self: *const Editor, buf: *const Buffer, x: i32, y: i32) ?Pos {
        if (self.text_area.isEmpty()) return null;
        if (!self.area.contains(x, y)) return null;
        var row = @divFloor(y - self.text_area.y, self.line_h);
        if (row < 0) row = 0;
        const total: i32 = @intCast(buf.lineCount());
        var ln: i32 = self.view.first_line;
        var seen: i32 = 0;
        while (seen < row) : (seen += 1) {
            const nxt = self.nextVisible(buf, @intCast(ln));
            if (nxt == @as(u32, @intCast(ln))) break;
            ln = @intCast(nxt);
        }
        ln = std.math.clamp(ln, 0, total - 1);
        const line = buf.line(@intCast(ln));
        const rel = x - (self.text_area.x - self.view.hscroll);
        return .{ .line = @intCast(ln), .col = self.xToCol(line, rel) };
    }

    /// Screen rect of a caret in the last drawn layout (`null` when the line is
    /// not visible). Used by the app to anchor `widgets` popups.
    pub fn caretRect(self: *const Editor, buf: *const Buffer) ?gfx.Rect {
        if (self.text_area.isEmpty()) return null;
        const head = self.cursor();
        const row = @as(i32, @intCast(head.line)) - self.view.first_line;
        if (row < 0 or row >= self.rows) return null;
        const x = self.text_area.x + self.colToX(buf.line(head.line), head.col) - self.view.hscroll;
        return gfx.Rect.init(x, self.text_area.y + row * self.line_h, @max(1, @divTrunc(self.char_w, 6)), self.line_h);
    }

    fn tabWidth(self: *const Editor) u32 {
        return @max(1, @as(u32, self.opts.tab_width));
    }

    // -- editing pipeline ---------------------------------------------------

    fn commitPlan(self: *Editor, buf: *Buffer, plan: *EditPlan) !void {
        if (plan.cursors.items.len == 0) return;
        if (plan.edits.items.len > 0) try buf.applyEdits(plan.edits.items);
        self.cursors.clearRetainingCapacity();
        try self.cursors.appendSlice(plan.cursors.items);
        self.ensurePrimary();
        self.goal_col = null;
        self.revealPrimary(buf);
    }

    /// Insert `text` at every cursor (auto-indent after newlines). Bracket
    /// pairing is **off** — this is the paste path. An empty `text` deletes the
    /// selection (cut).
    pub fn insertText(self: *Editor, buf: *Buffer, text: []const u8) !void {
        try self.planInsert(buf, text, false);
    }

    /// Type `text` (keyboard path): auto-indent plus bracket auto-pairing.
    pub fn typeText(self: *Editor, buf: *Buffer, text: []const u8) !void {
        try self.planInsert(buf, text, true);
    }

    fn planInsert(self: *Editor, buf: *Buffer, text: []const u8, pair: bool) !void {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const sa = arena.allocator();
        var plan = EditPlan.init(self.alloc);
        defer plan.deinit();
        self.ensurePrimary();
        const tw = self.tabWidth();

        for (self.cursors.items) |cur| {
            const closer: u8 = if (pair and text.len == 1) pairClose(text[0]) else 0;
            if (cur.range()) |r| {
                const inner = try sliceDoc(sa, buf, r[0], r[1]);
                var repl: []const u8 = undefined;
                if (closer != 0 and inner.len > 0) {
                    // Wrap the selection: "(" -> "(" + sel + ")".
                    var b = std.ArrayList(u8).init(sa);
                    try b.append(text[0]);
                    try b.appendSlice(inner);
                    try b.append(closer);
                    repl = try b.toOwnedSlice();
                } else {
                    repl = try autoIndent(sa, buf, cur, text, tw);
                }
                try plan.add(.{ .from = r[0], .to = r[1], .text = repl }, .{
                    .head = advancePos(r[0], repl),
                    .anchor = null,
                });
                continue;
            }

            const head = cur.head;
            const line = buf.line(head.line);
            if (closer != 0) {
                var b = std.ArrayList(u8).init(sa);
                try b.append(text[0]);
                try b.append(closer);
                const s = try b.toOwnedSlice();
                try plan.add(.{ .from = head, .to = head, .text = s }, .{
                    .head = .{ .line = head.line, .col = head.col + 1 },
                    .anchor = null,
                });
                continue;
            }
            if (pair and text.len == 1 and isCloser(text[0]) and
                head.col < line.len and line[head.col] == text[0])
            {
                // Type over the auto-inserted closer instead of doubling it.
                try plan.add(.{ .from = head, .to = head, .text = "" }, .{
                    .head = .{ .line = head.line, .col = head.col + 1 },
                    .anchor = null,
                });
                continue;
            }
            const s = try autoIndent(sa, buf, cur, text, tw);
            try plan.add(.{ .from = head, .to = head, .text = s }, .{
                .head = advancePos(head, s),
                .anchor = null,
            });
        }
        try self.commitPlan(buf, &plan);
    }

    /// Backspace at every cursor (deletes selections, joins lines, and backs
    /// out of indentation to the previous tab stop).
    pub fn backspace(self: *Editor, buf: *Buffer) !void {
        var plan = EditPlan.init(self.alloc);
        defer plan.deinit();
        self.ensurePrimary();
        const tw = self.tabWidth();
        for (self.cursors.items) |cur| {
            if (cur.range()) |r| {
                try plan.add(.{ .from = r[0], .to = r[1], .text = "" }, .{ .head = r[0], .anchor = null });
                continue;
            }
            const h = cur.head;
            const line = buf.line(h.line);
            var lead: u32 = 0;
            while (lead < line.len and (line[lead] == ' ' or line[lead] == '\t')) lead += 1;
            if (h.col > 0 and h.col <= lead and line[h.col - 1] == ' ') {
                const back: u32 = if (h.col % tw == 0) tw else h.col % tw;
                const n = @min(back, h.col);
                const from = Pos{ .line = h.line, .col = h.col - n };
                try plan.add(.{ .from = from, .to = h, .text = "" }, .{ .head = from, .anchor = null });
                continue;
            }
            if (h.col > 0) {
                const from = Pos{ .line = h.line, .col = prevBoundary(line, h.col) };
                try plan.add(.{ .from = from, .to = h, .text = "" }, .{ .head = from, .anchor = null });
            } else if (h.line > 0) {
                const plen = buf.lineLen(h.line - 1);
                const from = Pos{ .line = h.line - 1, .col = plen };
                try plan.add(.{ .from = from, .to = h, .text = "" }, .{ .head = from, .anchor = null });
            }
        }
        try self.commitPlan(buf, &plan);
    }

    /// Forward delete at every cursor.
    pub fn deleteForward(self: *Editor, buf: *Buffer) !void {
        var plan = EditPlan.init(self.alloc);
        defer plan.deinit();
        self.ensurePrimary();
        for (self.cursors.items) |cur| {
            if (cur.range()) |r| {
                try plan.add(.{ .from = r[0], .to = r[1], .text = "" }, .{ .head = r[0], .anchor = null });
                continue;
            }
            const h = cur.head;
            const line = buf.line(h.line);
            if (h.col < line.len) {
                const to = Pos{ .line = h.line, .col = nextBoundary(line, h.col) };
                try plan.add(.{ .from = h, .to = to, .text = "" }, .{ .head = h, .anchor = null });
            } else if (h.line + 1 < buf.lineCount()) {
                const to = Pos{ .line = h.line + 1, .col = 0 };
                try plan.add(.{ .from = h, .to = to, .text = "" }, .{ .head = h, .anchor = null });
            }
        }
        try self.commitPlan(buf, &plan);
    }

    /// Tab / Shift+Tab: indent or outdent the selected lines, or (with no
    /// selection) insert spaces up to the next tab stop.
    pub fn tab(self: *Editor, buf: *Buffer, outdent: bool) !void {
        var any_selection = false;
        for (self.cursors.items) |cur| {
            if (cur.range() != null) any_selection = true;
        }
        if (any_selection) {
            _ = try self.indentLines(buf, outdent);
            return;
        }
        if (outdent) {
            _ = try self.indentLines(buf, true);
            return;
        }
        const tw = self.tabWidth();
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const sa = arena.allocator();
        var plan = EditPlan.init(self.alloc);
        defer plan.deinit();
        for (self.cursors.items) |cur| {
            const h = cur.head;
            const width = self.colToX(buf.line(h.line), h.col);
            const spaces: u32 = tw - @as(u32, @intCast(@divTrunc(@mod(width, @as(i32, @intCast(tw)) * self.char_w), self.char_w)));
            var b = std.ArrayList(u8).init(sa);
            try b.appendNTimes(' ', spaces);
            const s = try b.toOwnedSlice();
            try plan.add(.{ .from = h, .to = h, .text = s }, .{ .head = advancePos(h, s), .anchor = null });
        }
        try self.commitPlan(buf, &plan);
    }

    // -- line oriented commands --------------------------------------------

    fn lineRangeOf(cur: Cursor) [2]u32 {
        if (cur.range()) |r| {
            var b = r[1].line;
            if (r[1].col == 0 and b > r[0].line) b -= 1;
            return .{ r[0].line, b };
        }
        return .{ cur.head.line, cur.head.line };
    }

    fn collectLines(self: *Editor, out: *std.ArrayList(u32)) !void {
        for (self.cursors.items) |cur| {
            const r = lineRangeOf(cur);
            var ln = r[0];
            while (ln <= r[1]) : (ln += 1) {
                var seen = false;
                for (out.items) |e| {
                    if (e == ln) seen = true;
                }
                if (!seen) try out.append(ln);
            }
        }
        std.mem.sort(u32, out.items, {}, std.sort.asc(u32));
    }

    /// Indent (or outdent) every line touched by a cursor. Whole-line
    /// selections are preserved.
    pub fn indentLines(self: *Editor, buf: *Buffer, outdent: bool) !bool {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const sa = arena.allocator();
        var lines = std.ArrayList(u32).init(sa);
        try self.collectLines(&lines);
        if (lines.items.len == 0) return false;
        const tw = self.tabWidth();
        var plan = EditPlan.init(self.alloc);
        defer plan.deinit();
        var deltas = std.ArrayList(Delta).init(sa);

        for (lines.items) |ln| {
            const text = buf.line(ln);
            if (!outdent) {
                var b = std.ArrayList(u8).init(sa);
                try b.appendNTimes(' ', tw);
                const sp = try b.toOwnedSlice();
                try plan.edits.append(.{ .from = .{ .line = ln, .col = 0 }, .to = .{ .line = ln, .col = 0 }, .text = sp });
                try deltas.append(.{ .line = ln, .delta = @intCast(tw) });
            } else {
                var removable: u32 = 0;
                while (removable < text.len and removable < tw and text[removable] == ' ') removable += 1;
                if (removable == 0 and text.len > 0 and text[0] == '\t') removable = 1;
                if (removable > 0) {
                    try plan.edits.append(.{ .from = .{ .line = ln, .col = 0 }, .to = .{ .line = ln, .col = removable }, .text = "" });
                }
                try deltas.append(.{ .line = ln, .delta = -@as(i32, @intCast(removable)) });
            }
        }
        try self.lineCursors(buf, &plan, deltas.items);
        try self.commitPlan(buf, &plan);
        return true;
    }

    /// Re-anchor cursors onto whole lines after a line-level edit.
    fn lineCursors(self: *Editor, buf: *const Buffer, plan: *EditPlan, deltas: []const Delta) !void {
        for (self.cursors.items) |cur| {
            const r = lineRangeOf(cur);
            var delta_b: i32 = 0;
            var delta_a: i32 = 0;
            for (deltas) |d| {
                if (d.line == r[1]) delta_b = d.delta;
                if (d.line == r[0]) delta_a = d.delta;
            }
            if (cur.range() == null) {
                const h = cur.head;
                const col = @max(0, @as(i32, @intCast(h.col)) + delta_a);
                try plan.cursors.append(.{
                    .head = .{ .line = h.line, .col = @as(u32, @intCast(@min(col, @as(i32, @intCast(buf.lineLen(h.line))) + @max(0, delta_a)))) },
                    .anchor = null,
                });
            } else {
                try plan.cursors.append(.{
                    .head = .{ .line = r[1], .col = @intCast(@max(0, @as(i32, @intCast(buf.lineLen(r[1]))) + delta_b)) },
                    .anchor = .{ .line = r[0], .col = 0 },
                });
            }
        }
    }

    /// Toggle `// ` line comments over every touched line.
    pub fn toggleComment(self: *Editor, buf: *Buffer) !bool {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const sa = arena.allocator();
        var lines = std.ArrayList(u32).init(sa);
        try self.collectLines(&lines);
        if (lines.items.len == 0) return false;

        var all_commented = true;
        var any_text = false;
        for (lines.items) |ln| {
            const text = buf.line(ln);
            const lead = leadingSpaces(text);
            if (lead >= text.len) continue; // blank line
            any_text = true;
            if (!std.mem.startsWith(u8, text[lead..], "//")) all_commented = false;
        }
        if (!any_text) return false;

        var plan = EditPlan.init(self.alloc);
        defer plan.deinit();
        var deltas = std.ArrayList(Delta).init(sa);

        for (lines.items) |ln| {
            const text = buf.line(ln);
            const lead = leadingSpaces(text);
            if (lead >= text.len) {
                try deltas.append(.{ .line = ln, .delta = 0 });
                continue;
            }
            if (all_commented) {
                const rest = text[lead..];
                const remove: u32 = if (std.mem.startsWith(u8, rest, "// ")) 3 else 2;
                try plan.edits.append(.{
                    .from = .{ .line = ln, .col = lead },
                    .to = .{ .line = ln, .col = lead + remove },
                    .text = "",
                });
                try deltas.append(.{ .line = ln, .delta = -@as(i32, @intCast(remove)) });
            } else {
                try plan.edits.append(.{
                    .from = .{ .line = ln, .col = lead },
                    .to = .{ .line = ln, .col = lead },
                    .text = "// ",
                });
                try deltas.append(.{ .line = ln, .delta = 3 });
            }
        }
        try self.lineCursors(buf, &plan, deltas.items);
        try self.commitPlan(buf, &plan);
        return true;
    }

    /// Delete every line touched by a cursor.
    pub fn deleteLines(self: *Editor, buf: *Buffer) !bool {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const sa = arena.allocator();
        var lines = std.ArrayList(u32).init(sa);
        try self.collectLines(&lines);
        if (lines.items.len == 0) return false;
        if (lines.items.len >= buf.lineCount()) {
            // Deleting everything: leave one empty line.
            var plan = EditPlan.init(self.alloc);
            defer plan.deinit();
            const last: u32 = buf.lineCount() - 1;
            try plan.edits.append(.{
                .from = .{ .line = 0, .col = 0 },
                .to = .{ .line = last, .col = buf.lineLen(last) },
                .text = "",
            });
            try plan.cursors.append(.{ .head = .{}, .anchor = null });
            try self.commitPlan(buf, &plan);
            return true;
        }
        var plan = EditPlan.init(self.alloc);
        defer plan.deinit();
        var i: usize = lines.items.len;
        while (i > 0) {
            i -= 1;
            try plan.edits.append(deleteLineEdit(buf, lines.items[i]));
        }
        try plan.cursors.append(.{
            .head = .{ .line = lines.items[0], .col = 0 },
            .anchor = null,
        });
        try self.commitPlan(buf, &plan);
        return true;
    }

    /// Alt+Up — move the touched lines above the previous line.
    pub fn moveLinesUp(self: *Editor, buf: *Buffer) !bool {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const sa = arena.allocator();
        var plan = EditPlan.init(self.alloc);
        defer plan.deinit();
        var moved = false;
        for (self.cursors.items) |cur| {
            const r = lineRangeOf(cur);
            if (r[0] == 0) {
                try plan.cursors.append(cur);
                continue;
            }
            const prev = try sa.dupe(u8, buf.line(r[0] - 1));
            var b = std.ArrayList(u8).init(sa);
            try b.append('\n');
            try b.appendSlice(prev);
            const text = try b.toOwnedSlice();
            const end_col = buf.lineLen(r[1]);
            try plan.edits.append(.{ .from = .{ .line = r[1], .col = end_col }, .to = .{ .line = r[1], .col = end_col }, .text = text });
            try plan.edits.append(deleteLineEdit(buf, r[0] - 1));
            try plan.cursors.append(.{
                .head = .{ .line = cur.head.line - 1, .col = cur.head.col },
                .anchor = if (cur.anchor) |a| Pos{ .line = a.line - 1, .col = a.col } else null,
            });
            moved = true;
        }
        if (!moved) return false;
        try self.commitPlan(buf, &plan);
        return true;
    }

    /// Alt+Down — move the touched lines below the next line.
    pub fn moveLinesDown(self: *Editor, buf: *Buffer) !bool {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const sa = arena.allocator();
        var plan = EditPlan.init(self.alloc);
        defer plan.deinit();
        var moved = false;
        const last: u32 = buf.lineCount() - 1;
        for (self.cursors.items) |cur| {
            const r = lineRangeOf(cur);
            if (r[1] >= last) {
                try plan.cursors.append(cur);
                continue;
            }
            const next = try sa.dupe(u8, buf.line(r[1] + 1));
            var b = std.ArrayList(u8).init(sa);
            try b.appendSlice(next);
            try b.append('\n');
            const text = try b.toOwnedSlice();
            try plan.edits.append(.{ .from = .{ .line = r[0], .col = 0 }, .to = .{ .line = r[0], .col = 0 }, .text = text });
            try plan.edits.append(deleteLineEdit(buf, r[1] + 1));
            try plan.cursors.append(.{
                .head = .{ .line = cur.head.line + 1, .col = cur.head.col },
                .anchor = if (cur.anchor) |a| Pos{ .line = a.line + 1, .col = a.col } else null,
            });
            moved = true;
        }
        if (!moved) return false;
        try self.commitPlan(buf, &plan);
        return true;
    }

    /// Shift+Alt+Down — duplicate the touched lines below themselves.
    pub fn duplicateLines(self: *Editor, buf: *Buffer) !bool {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const sa = arena.allocator();
        var plan = EditPlan.init(self.alloc);
        defer plan.deinit();
        for (self.cursors.items) |cur| {
            const r = lineRangeOf(cur);
            var b = std.ArrayList(u8).init(sa);
            var ln = r[0];
            while (ln <= r[1]) : (ln += 1) {
                try b.append('\n');
                try b.appendSlice(buf.line(ln));
            }
            const text = try b.toOwnedSlice();
            const end_col = buf.lineLen(r[1]);
            try plan.edits.append(.{ .from = .{ .line = r[1], .col = end_col }, .to = .{ .line = r[1], .col = end_col }, .text = text });
            const shift: i32 = @intCast(r[1] - r[0] + 1);
            try plan.cursors.append(.{
                .head = .{ .line = @intCast(@as(i32, @intCast(cur.head.line)) + shift), .col = cur.head.col },
                .anchor = if (cur.anchor) |a| Pos{ .line = @intCast(@as(i32, @intCast(a.line)) + shift), .col = a.col } else null,
            });
        }
        try self.commitPlan(buf, &plan);
        return true;
    }

    // -- leave the undo commands to the buffer ------------------------------

    pub fn undo(self: *Editor, buf: *Buffer) !bool {
        if (!buf.undo()) return false;
        self.clampCursors(buf);
        return true;
    }

    pub fn redo(self: *Editor, buf: *Buffer) !bool {
        if (!buf.redo()) return false;
        self.clampCursors(buf);
        return true;
    }

    fn clampCursors(self: *Editor, buf: *const Buffer) void {
        self.ensurePrimary();
        for (self.cursors.items) |*c| {
            c.head = buf.clamp(c.head);
            if (c.anchor) |a| c.anchor = buf.clamp(a);
        }
        self.goal_col = null;
        self.revealPrimary(buf);
    }

    // -- find ---------------------------------------------------------------

    /// Recompute `find.hits` from the current query (literal, no regex).
    pub fn updateSearch(self: *Editor, buf: *const Buffer) void {
        self.find.hits.clearRetainingCapacity();
        self.find.applied = false;
        const q = self.find.query.items;
        if (q.len == 0) {
            self.find.active = 0;
            return;
        }
        var ln: u32 = 0;
        const total = buf.lineCount();
        while (ln < total) : (ln += 1) {
            const line = buf.line(ln);
            if (line.len < q.len) continue;
            var i: usize = 0;
            while (i + q.len <= line.len) {
                const win = line[i .. i + q.len];
                const hit = if (self.find.case_sensitive)
                    std.mem.eql(u8, win, q)
                else
                    std.ascii.eqlIgnoreCase(win, q);
                if (hit) {
                    self.find.hits.append(.{ .line = ln, .col = @intCast(i), .len = @intCast(q.len) }) catch return;
                    if (self.find.hits.items.len >= max_find_hits) return;
                }
                i += 1;
            }
        }
        if (self.find.active >= self.find.hits.items.len) self.find.active = 0;
    }

    pub fn findNext(self: *Editor, buf: *const Buffer) void {
        const n = self.find.hits.items.len;
        if (n == 0) return;
        if (self.find.applied) {
            self.find.active = (self.find.active + 1) % n;
        } else {
            self.find.active = 0;
        }
        self.gotoHit(buf, self.find.active);
    }

    pub fn findPrev(self: *Editor, buf: *const Buffer) void {
        const n = self.find.hits.items.len;
        if (n == 0) return;
        if (self.find.applied) {
            self.find.active = if (self.find.active == 0) n - 1 else self.find.active - 1;
        } else {
            self.find.active = n - 1;
        }
        self.gotoHit(buf, self.find.active);
    }

    fn gotoHit(self: *Editor, buf: *const Buffer, i: usize) void {
        if (i >= self.find.hits.items.len) return;
        const h = self.find.hits.items[i];
        const from = Pos{ .line = h.line, .col = h.col };
        const to = Pos{ .line = h.line, .col = h.col + h.len };
        self.ensurePrimary();
        self.cursors.items.len = 1;
        self.cursors.items[0] = .{ .head = to, .anchor = from };
        self.find.applied = true;
        self.revealPos(buf, from);
    }

    // -- completion ---------------------------------------------------------

    /// Open the completion list. `items` must outlive the popup (app arena).
    pub fn setCompletions(self: *Editor, items: []const lang.Completion, replace_from: Pos) void {
        self.comp.items = items;
        self.comp.replace_from = replace_from;
        self.comp.sel = 0;
        self.comp.open = items.len > 0;
    }

    pub fn clearCompletions(self: *Editor) void {
        self.comp.items = &.{};
        self.comp.open = false;
        self.comp.sel = 0;
    }

    pub fn acceptCompletion(self: *Editor, buf: *Buffer) !bool {
        if (!self.comp.open or self.comp.items.len == 0) return false;
        const item = self.comp.items[@min(self.comp.sel, self.comp.items.len - 1)];
        const text = if (item.insert.len > 0) item.insert else item.label;
        const head = self.cursor();
        const pair = Pos.order(buf.clamp(self.comp.replace_from), buf.clamp(head));
        self.clearCompletions();
        var plan = EditPlan.init(self.alloc);
        defer plan.deinit();
        try plan.add(.{ .from = pair[0], .to = pair[1], .text = text }, .{
            .head = advancePos(pair[0], text),
            .anchor = null,
        });
        try self.commitPlan(buf, &plan);
        return true;
    }

    // -- hover --------------------------------------------------------------

    pub fn setHover(self: *Editor, text: []const u8, at: Pos) void {
        self.hover = .{ .text = text, .at = at, .open = text.len > 0 };
    }

    pub fn clearHover(self: *Editor) void {
        self.hover = .{};
    }

    // -- Ctrl+D -------------------------------------------------------------

    /// Select the word at the caret, then each next occurrence, one press at a
    /// time (Ctrl+D). All cursors keep their own selection.
    pub fn selectNextOccurrence(self: *Editor, buf: *const Buffer) void {
        self.ensurePrimary();
        const primary = self.cursors.items[0];
        var needle: []const u8 = "";
        var from: Pos = .{};

        if (primary.range()) |r| {
            const a = buf.offsetOf(r[0]);
            const b = buf.offsetOf(r[1]);
            const text = buf.textAlloc(self.alloc) catch return;
            defer self.alloc.free(text);
            needle = text[a..@min(b, text.len)];
            from = r[1];
        } else {
            // First press: just select the word under the caret.
            const w = buf.wordAt(primary.head);
            if (w.isEmpty()) return;
            self.cursors.items[0] = .{ .head = w.end, .anchor = w.start };
            return;
        }
        if (needle.len == 0 or std.mem.indexOfScalar(u8, needle, '\n') != null) return;

        const text = buf.textAlloc(self.alloc) catch return;
        defer self.alloc.free(text);
        const start_off = @min(buf.offsetOf(from), text.len);
        const found = std.mem.indexOfPos(u8, text, start_off, needle) orelse
            (std.mem.indexOf(u8, text, needle) orelse return);
        const s = buf.posFromOffset(found);
        const e = buf.posFromOffset(found + needle.len);
        for (self.cursors.items) |c| {
            if (c.head.eql(e) and c.anchor != null and c.anchor.?.eql(s)) return;
        }
        self.cursors.insert(0, .{ .head = e, .anchor = s }) catch {};
    }

    // -- events -------------------------------------------------------------

    pub fn handleEvent(self: *Editor, ev: platform.Event, buf: *Buffer, an: ?*const lang.Analysis) !Action {
        _ = an;
        switch (ev) {
            .focus => |f| {
                self.focused = f;
                return .none;
            },
            .text => |t| {
                if (t.len == 0) return .none;
                self.comp.open = false;
                self.clearHover();
                try self.typeText(buf, t);
                return .changed;
            },
            .key_char => |kc| return self.handleChar(kc, buf),
            .key_down => |k| return self.handleKey(k, buf),
            .mouse_down => |m| {
                self.onMouseDown(buf, m);
                return .none;
            },
            .mouse_move => |m| {
                if (self.dragging) {
                    if (self.posFromPoint(buf, m.x, m.y)) |p| {
                        self.cursors.items.len = 1;
                        self.cursors.items[0].head = p;
                    }
                }
                return .none;
            },
            .mouse_up => {
                self.dragging = false;
                return .none;
            },
            .wheel => |w| {
                if (!self.area.contains(w.x, w.y)) return .none;
                self.scrollBy(buf, -w.amount * 3);
                return .none;
            },
            else => return .none,
        }
    }

    /// A printable key with Ctrl and/or Alt down (`platform.CharEvent`).
    fn handleChar(self: *Editor, kc: platform.CharEvent, buf: *Buffer) !Action {
        const m = kc.mods;
        const ch = std.ascii.toLower(kc.ch);
        if (m.ctrl) {
            switch (ch) {
                'a' => {
                    self.selectAll(buf);
                    return .none;
                },
                'c' => return .copy,
                'd' => {
                    self.selectNextOccurrence(buf);
                    return .none;
                },
                'f' => return if (m.shift) .request_format else .request_find,
                'g', 'n' => {
                    if (m.shift) self.findPrev(buf) else self.findNext(buf);
                    return .none;
                },
                'h' => return .request_hover,
                'k' => {
                    if (!m.shift) return .none; // reserved for chords
                    _ = try self.deleteLines(buf);
                    return .changed;
                },
                's' => return if (m.shift) .request_format else .save,
                'v' => return .paste,
                'w' => return .close,
                'x' => return .cut,
                'y' => {
                    _ = try self.redo(buf);
                    return .changed;
                },
                'z' => {
                    if (m.shift) {
                        _ = try self.redo(buf);
                    } else {
                        _ = try self.undo(buf);
                    }
                    return .changed;
                },
                '/', '\\' => {
                    _ = try self.toggleComment(buf);
                    return .changed;
                },
                '[', ']' => {
                    // Ctrl+[ / Ctrl+] : fold / unfold the block at the caret.
                    const line = self.cursor().line;
                    if (self.isFolded(line)) {
                        _ = self.toggleFold(line);
                    } else if (self.isFoldStart(line)) {
                        _ = self.toggleFold(line);
                    } else {
                        // Not on a header: collapse the enclosing fold if any.
                        for (self.fold_spans.items) |sp| {
                            if (line > sp.start and line <= sp.end) {
                                _ = self.toggleFold(sp.start);
                                break;
                            }
                        }
                    }
                    return .none;
                },
                else => return .none,
            }
        }
        if (m.alt) {
            switch (ch) {
                'f' => return .request_format,
                else => return .none,
            }
        }
        // Lenient fallback: a backend that reports every keystroke through
        // `key_char` still gets plain typing.
        const one = [_]u8{kc.ch};
        self.comp.open = false;
        try self.typeText(buf, &one);
        return .changed;
    }

    fn handleKey(self: *Editor, k: platform.KeyEvent, buf: *Buffer) !Action {
        const m = k.mods;
        // The completion list consumes navigation keys first.
        if (self.comp.open) {
            switch (k.key) {
                .down => {
                    if (self.comp.items.len > 0) self.comp.sel = (self.comp.sel + 1) % self.comp.items.len;
                    return .none;
                },
                .up => {
                    if (self.comp.items.len > 0) self.comp.sel = if (self.comp.sel == 0) self.comp.items.len - 1 else self.comp.sel - 1;
                    return .none;
                },
                .enter, .tab => {
                    if (try self.acceptCompletion(buf)) return .changed;
                    return .none;
                },
                .esc => {
                    self.clearCompletions();
                    return .none;
                },
                else => self.comp.open = false,
            }
        }

        switch (k.key) {
            .enter => {
                self.clearHover();
                try self.typeText(buf, "\n");
                return .changed;
            },
            .tab => {
                try self.tab(buf, m.shift);
                return .changed;
            },
            .backspace => {
                try self.backspace(buf);
                return .changed;
            },
            .del => {
                if (m.shift) {
                    _ = try self.deleteLines(buf);
                } else {
                    try self.deleteForward(buf);
                }
                return .changed;
            },
            .space => {
                if (m.ctrl) return .request_completion;
                try self.typeText(buf, " ");
                return .changed;
            },
            .left => {
                self.moveDir(buf, .left, m.shift, m.ctrl);
                return .none;
            },
            .right => {
                self.moveDir(buf, .right, m.shift, m.ctrl);
                return .none;
            },
            .up => {
                if (m.alt and m.shift) {
                    _ = try self.duplicateLines(buf);
                    return .changed;
                }
                if (m.alt) {
                    _ = try self.moveLinesUp(buf);
                    return .changed;
                }
                self.moveVertical(buf, -1, m.shift);
                return .none;
            },
            .down => {
                if (m.alt and m.shift) {
                    _ = try self.duplicateLines(buf);
                    return .changed;
                }
                if (m.alt) {
                    _ = try self.moveLinesDown(buf);
                    return .changed;
                }
                self.moveVertical(buf, 1, m.shift);
                return .none;
            },
            .home => {
                self.moveHome(buf, m.ctrl, m.shift);
                return .none;
            },
            .end => {
                self.moveEnd(buf, m.ctrl, m.shift);
                return .none;
            },
            .page_up => {
                self.moveVertical(buf, -@as(i32, @max(1, self.rows - 1)), m.shift);
                return .none;
            },
            .page_down => {
                self.moveVertical(buf, @max(1, self.rows - 1), m.shift);
                return .none;
            },
            .esc => {
                self.comp.open = false;
                self.clearHover();
                return .escape;
            },
            .f3 => return if (m.shift) .find_prev else .find_next,
            .f12 => return .request_definition,
            .f5 => return .request_format,
            else => return .none,
        }
    }

    fn afterMove(self: *Editor) void {
        self.goal_col = null;
    }

    const Dir = enum { left, right };

    fn moveDir(self: *Editor, buf: *const Buffer, dir: Dir, extend: bool, word: bool) void {
        self.ensurePrimary();
        self.afterMove();
        for (self.cursors.items) |*c| {
            const old = c.head;
            var head = old;
            const line = buf.line(old.line);
            switch (dir) {
                .left => {
                    if (word and old.col > 0) {
                        head = .{ .line = old.line, .col = wordLeft(line, old.col) };
                    } else if (old.col > 0) {
                        head = .{ .line = old.line, .col = prevBoundary(line, old.col) };
                    } else if (old.line > 0) {
                        head = .{ .line = old.line - 1, .col = buf.lineLen(old.line - 1) };
                    }
                },
                .right => {
                    if (word and old.col < line.len) {
                        head = .{ .line = old.line, .col = wordRight(line, old.col) };
                    } else if (old.col < line.len) {
                        head = .{ .line = old.line, .col = nextBoundary(line, old.col) };
                    } else if (old.line + 1 < buf.lineCount()) {
                        head = .{ .line = old.line + 1, .col = 0 };
                    }
                },
            }
            if (!extend and c.range() != null) {
                // Collapse the selection to its edge instead of moving.
                const r = c.range().?;
                head = switch (dir) {
                    .left => r[0],
                    .right => r[1],
                };
            }
            if (extend) {
                if (c.anchor == null) c.anchor = c.head;
            } else {
                c.anchor = null;
            }
            c.head = buf.clamp(head);
        }
        self.revealPrimary(buf);
    }

    fn moveVertical(self: *Editor, buf: *const Buffer, delta: i32, extend: bool) void {
        self.ensurePrimary();
        if (self.goal_col == null) self.goal_col = self.cursors.items[0].head.col;
        const goal = self.goal_col.?;
        const total: i32 = @intCast(buf.lineCount());
        for (self.cursors.items) |*c| {
            var ln: i32 = @intCast(c.head.line);
            if (delta != 0) {
                var step: i32 = 0;
                const dir: i32 = if (delta > 0) 1 else -1;
                const want: i32 = if (delta < 0) -delta else delta;
                while (step < want) : (step += 1) {
                    const moved = if (dir > 0)
                        self.nextVisible(buf, @intCast(ln))
                    else
                        self.prevVisible(@intCast(ln));
                    if (moved == @as(u32, @intCast(ln))) break;
                    ln = @intCast(moved);
                }
            }
            ln = std.math.clamp(ln, 0, total - 1);
            const col = @min(goal, buf.lineLen(@intCast(ln)));
            if (extend) {
                if (c.anchor == null) c.anchor = c.head;
            } else {
                c.anchor = null;
            }
            c.head = .{ .line = @intCast(ln), .col = col };
        }
        self.revealPrimary(buf);
    }

    /// Home: smart jump to the first non-blank column (then to column 0).
    /// Ctrl+Home jumps to the start of the document.
    fn moveHome(self: *Editor, buf: *const Buffer, doc_start: bool, extend: bool) void {
        self.ensurePrimary();
        self.afterMove();
        for (self.cursors.items) |*c| {
            var target: Pos = .{ .line = 0, .col = 0 };
            if (!doc_start) {
                const line = buf.line(c.head.line);
                const lead = leadingSpaces(line);
                var col: u32 = 0;
                if (lead < line.len) col = if (c.head.col == lead) 0 else lead;
                target = .{ .line = c.head.line, .col = col };
            }
            if (extend) {
                if (c.anchor == null) c.anchor = c.head;
            } else {
                c.anchor = null;
            }
            c.head = target;
        }
        self.revealPrimary(buf);
    }

    /// End (line end) / Ctrl+End (end of document).
    fn moveEnd(self: *Editor, buf: *const Buffer, doc_end: bool, extend: bool) void {
        self.ensurePrimary();
        self.afterMove();
        const last: u32 = buf.lineCount() - 1;
        for (self.cursors.items) |*c| {
            const target = if (doc_end)
                Pos{ .line = last, .col = buf.lineLen(last) }
            else
                Pos{ .line = c.head.line, .col = buf.lineLen(c.head.line) };
            if (extend) {
                if (c.anchor == null) c.anchor = c.head;
            } else {
                c.anchor = null;
            }
            c.head = target;
        }
        self.revealPrimary(buf);
    }

    fn onMouseDown(self: *Editor, buf: *const Buffer, m: platform.MouseEvent) void {
        // Clicking the fold marker in the gutter toggles that region.
        if (!self.gutter.isEmpty() and self.gutter.contains(m.x, m.y)) {
            const row = @divFloor(m.y - self.text_area.y, self.line_h);
            if (row >= 0) {
                var ln = self.view.first_line;
                var i: i32 = 0;
                while (i < row) : (i += 1) {
                    const nxt = self.nextVisible(buf, @intCast(ln));
                    if (nxt == @as(u32, @intCast(ln))) break;
                    ln = @intCast(nxt);
                }
                if (ln >= 0 and ln < buf.lineCount()) {
                    _ = self.toggleFold(@intCast(ln));
                }
            }
            return;
        }
        const p = self.posFromPoint(buf, m.x, m.y) orelse return;
        self.dragging = true;
        if (m.clicks >= 3) {
            const line = buf.line(p.line);
            const r = buffer_mod.Cursor{ .head = .{ .line = p.line, .col = @intCast(line.len) }, .anchor = .{ .line = p.line, .col = 0 } };
            if (m.mods.ctrl) {
                self.addCursorAt(buf, r.head, r.anchor);
            } else {
                self.ensurePrimary();
                self.cursors.items.len = 1;
                self.cursors.items[0] = r;
            }
            return;
        }
        if (m.clicks == 2) {
            const w = buf.wordAt(p);
            const target = buffer_mod.Cursor{ .head = w.end, .anchor = if (w.isEmpty()) null else w.start };
            if (m.mods.ctrl) {
                self.addCursorAt(buf, target.head, target.anchor);
            } else {
                self.ensurePrimary();
                self.cursors.items.len = 1;
                self.cursors.items[0] = target;
            }
            return;
        }
        if (m.mods.ctrl) {
            self.addCursorAt(buf, p, null);
            return;
        }
        if (m.mods.shift) {
            self.ensurePrimary();
            if (self.cursors.items[0].anchor == null) self.cursors.items[0].anchor = self.cursors.items[0].head;
            self.cursors.items[0].head = p;
            return;
        }
        self.setCursor(buf, p);
        self.dragging = true;
    }

    // -----------------------------------------------------------------------
    // Drawing
    // -----------------------------------------------------------------------

    pub fn draw(self: *Editor, c: gfx.Canvas, area: gfx.Rect, th: theme_mod.Theme, buf: *const Buffer, an: ?*const lang.Analysis) void {
        if (area.isEmpty()) return;
        self.updateMetrics();
        const opt = gfx.TextOpt{ .scale = self.opts.font_scale };
        const line_h = self.line_h;
        self.area = area;
        self.ensurePrimary();

        c.fill(area, th.bg);
        c.pushClip(area);
        defer c.popClip();

        const total: i32 = @intCast(buf.lineCount());
        var text_area = area;
        self.gutter = gfx.Rect.init(area.x, area.y, 0, area.h);
        if (self.opts.show_line_numbers) {
            const digits = digitsOf(@intCast(total));
            const gw = @min(digits * self.char_w + 12, @divTrunc(area.w, 3));
            self.gutter = gfx.Rect.init(area.x, area.y, gw, area.h);
            c.fill(self.gutter, th.bg_gutter);
            c.vline(self.gutter.right() - 1, area.y, area.h, th.border);
            // 6px breathing room between the gutter rule and the code.
            text_area = gfx.Rect.init(area.x + gw + 6, area.y, area.w - gw - 6, area.h);
        }
        self.text_area = text_area;
        if (text_area.isEmpty()) return;
        c.pushClip(text_area);
        defer c.popClip();

        // Visible rows and view clamp.
        const rows = @max(1, @divTrunc(text_area.h, line_h));
        self.rows = rows;
        const max_first = @max(0, total - rows);
        self.view.first_line = std.math.clamp(self.view.first_line, 0, max_first);
        const first = self.view.first_line;

        // Refresh the foldable ranges (cheap: a handful per file) so folding
        // works from keyboard/mouse code that has no `Analysis` at hand.
        self.refreshFolds(an);

        // Collect the syntax spans / fold starts / diags that are on screen.
        self.span_scratch.clearRetainingCapacity();
        if (an) |analysis| {
            for (analysis.hl) |s| {
                const l: i32 = @intCast(s.line);
                if (l < first or l >= first + rows) continue;
                self.span_scratch.append(.{
                    .line = s.line,
                    .col = s.col,
                    .len = s.len,
                    .kind = @intFromEnum(s.kind),
                }) catch break;
                if (self.span_scratch.items.len > 4096) break;
            }
            std.mem.sort(Span, self.span_scratch.items, {}, spanLess);
        }
        var span_idx: usize = 0;
        var hit_idx: usize = 0;

        var vi: i32 = 0;
        var doc_line: i32 = first;
        while (vi < rows) : (vi += 1) {
            // Skip lines hidden inside a collapsed fold.
            while (doc_line < total and self.hidden(@intCast(doc_line))) : (doc_line += 1) {}
            const ln = doc_line;
            if (ln >= total) break;
            doc_line += 1;
            const line_no: u32 = @intCast(ln);
            const line = buf.line(line_no);
            const y = text_area.y + vi * line_h;

            // Current line background (primary cursor's line).
            if (line_no == self.cursor().line) {
                c.fill(gfx.Rect.init(area.x, y, area.w, line_h), th.bg_current_line);
            }

            // Gutter: line number + fold marker.
            if (self.opts.show_line_numbers) {
                var nbuf: [16]u8 = undefined;
                const num = std.fmt.bufPrint(&nbuf, "{d}", .{line_no + 1}) catch "";
                const nx = self.gutter.right() - 8 - self.runeW(num);
                const is_cur = line_no == self.cursor().line;
                c.text(nx, y + @divTrunc(line_h - c.textHeight(opt), 2), num, if (is_cur) th.gutter_text_active else th.gutter_text, opt);
                if (hasFoldAt(an, line_no)) {
                    // ▸ when collapsed, ▾ when expanded.
                    drawFoldMarker(c, self.gutter.x + 3, y + 3, !self.isFolded(line_no), th.fold_marker);
                }
            }

            // Collapsed fold hint, drawn last so the current-line background
            // cannot cover it.
            if (self.isFolded(line_no)) {
                if (self.foldEndAt(line_no)) |end| {
                    var hint: [48]u8 = undefined;
                    const txt = std.fmt.bufPrint(&hint, "  ... {d} lines folded", .{end - line_no}) catch "  ...";
                    const hx = text_area.x + self.colToX(line, @intCast(line.len)) - self.view.hscroll + 6;
                    const ty = y + @divTrunc(line_h - c.textHeight(opt), 2);
                    const tw = c.textWidth(txt, opt);
                    c.fill(gfx.Rect.init(hx - 2, ty - 1, tw + 4, c.textHeight(opt) + 2), th.bg_select);
                    c.text(hx, ty, txt, th.accent, opt);
                }
            }

            // Find hits (the list is ordered by line, so walk it with a cursor).
            while (hit_idx < self.find.hits.items.len and self.find.hits.items[hit_idx].line < line_no) hit_idx += 1;
            var hi = hit_idx;
            while (hi < self.find.hits.items.len and self.find.hits.items[hi].line == line_no) : (hi += 1) {
                const h = self.find.hits.items[hi];
                const hx = text_area.x + self.colToX(line, h.col) - self.view.hscroll;
                const hw = @max(self.char_w, self.runeW(line[@min(h.col, line.len)..@min(h.col + h.len, line.len)]));
                const color = if (hi == self.find.active and self.find.applied) th.find_hit_active else th.find_hit;
                c.fill(gfx.Rect.init(hx, y + 1, hw, line_h - 2), color);
            }

            // Selections.
            for (self.cursors.items) |cur| {
                const r = cur.range() orelse continue;
                if (line_no < r[0].line or line_no > r[1].line) continue;
                const col_a: u32 = if (line_no == r[0].line) r[0].col else 0;
                var col_b: u32 = if (line_no == r[1].line) r[1].col else @intCast(line.len);
                if (line_no < r[1].line) col_b = @intCast(line.len);
                const xa = text_area.x + self.colToX(line, col_a) - self.view.hscroll;
                var xb = text_area.x + self.colToX(line, col_b) - self.view.hscroll;
                if (line_no < r[1].line) xb = text_area.right();
                if (line_no > r[0].line) {
                    // continue from the very left edge
                }
                const x_start = if (line_no > r[0].line) text_area.x else xa;
                if (xb > x_start) {
                    c.fill(
                        gfx.Rect.init(x_start, y, xb - x_start, line_h),
                        if (self.focused) th.selection else th.selection_inactive,
                    );
                }
            }

            // Indentation guides.
            self.drawIndentGuides(c, th, text_area, y, line, line_h);

            // Text with syntax colours.
            const start_sel = self.span_scratch.items[span_idx..];
            var used: usize = 0;
            for (start_sel) |sp| {
                if (sp.line != line_no) break;
                used += 1;
            }
            self.drawLineText(c, th, opt, text_area, y, line, start_sel[0..used]);
            span_idx += used;
        }

        // Diagnostics: one pass over the (small, usually) diag list.
        if (an) |analysis| {
            for (analysis.diags) |d| {
                const row = @as(i32, @intCast(d.line)) - first;
                if (row < 0 or row >= rows) continue;
                const line = buf.line(d.line);
                const y = text_area.y + row * line_h;
                const dx = text_area.x + self.colToX(line, d.col) - self.view.hscroll;
                const seg_end = @min(d.col + @max(d.len, 1), @as(u32, @intCast(line.len)));
                var dw = self.colToX(line, seg_end) - self.colToX(line, d.col);
                if (dw < self.char_w) dw = self.char_w;
                const color = switch (d.severity) {
                    .err => th.err,
                    .warning => th.warn,
                    else => th.note,
                };
                c.fill(gfx.Rect.init(dx, y + line_h - 2, dw, 1), color);
            }
        }

        // Carets on top of everything.
        for (self.cursors.items, 0..) |cur, ci| {
            const row = @as(i32, @intCast(cur.head.line)) - first;
            if (row < 0 or row >= rows) continue;
            const y = text_area.y + row * line_h;
            const x = text_area.x + self.colToX(buf.line(cur.head.line), cur.head.col) - self.view.hscroll;
            const w = if (ci == 0) @max(2, @divTrunc(self.char_w, 4)) else @max(1, @divTrunc(self.char_w, 6));
            c.fill(gfx.Rect.init(x, y, w, line_h), th.cursor);
        }

        c.popClip(); // text area
        self.drawCompletions(c, th, opt, buf);
        self.drawHover(c, th, opt);
    }

    fn drawIndentGuides(self: *Editor, c: gfx.Canvas, th: theme_mod.Theme, text_area: gfx.Rect, y: i32, line: []const u8, line_h: i32) void {
        const tw = self.tabWidth();
        const lead = leadingSpaces(line);
        const levels = lead / tw;
        var k: u32 = 1;
        while (k <= levels) : (k += 1) {
            const gx = text_area.x + @as(i32, @intCast(k * tw)) * self.char_w - self.view.hscroll;
            if (gx < text_area.x or gx >= text_area.right()) continue;
            c.fill(gfx.Rect.init(gx, y, 1, line_h), th.indent_guide);
        }
    }

    fn drawLineText(self: *Editor, c: gfx.Canvas, th: theme_mod.Theme, opt: gfx.TextOpt, text_area: gfx.Rect, y: i32, line: []const u8, spans: []const Span) void {
        // Skip the horizontally scrolled-out prefix.
        var start: u32 = 0;
        if (self.view.hscroll > 0) start = self.xToCol(line, self.view.hscroll);
        var x = text_area.x + self.colToX(line, start) - self.view.hscroll;
        var cur: u32 = start;
        const ty = y + 2;

        for (spans) |sp| {
            if (sp.len == 0) continue;
            const seg_s = @max(sp.col, start);
            const seg_e: u32 = @min(sp.col + sp.len, @as(u32, @intCast(line.len)));
            if (seg_e <= seg_s) continue;
            if (seg_s > cur) {
                const gap = line[cur..seg_s];
                c.text(x, ty, gap, th.text, opt);
                x += self.runeW(gap);
                cur = seg_s;
            }
            if (seg_e > cur) {
                const seg = line[cur..seg_e];
                c.text(x, ty, seg, th.synColor(sp.kind), opt);
                x += self.runeW(seg);
                cur = seg_e;
            }
        }
        if (cur < line.len) c.text(x, ty, line[cur..], th.text, opt);
    }

    fn hasFoldAt(an: ?*const lang.Analysis, line_no: u32) bool {
        const analysis = an orelse return false;
        for (analysis.folds) |f| {
            if (f.start_line == line_no and f.end_line > f.start_line) return true;
        }
        return false;
    }

    fn drawCompletions(self: *Editor, c: gfx.Canvas, th: theme_mod.Theme, opt: gfx.TextOpt, buf: *const Buffer) void {
        if (!self.comp.open or self.comp.items.len == 0) return;
        if (self.area.isEmpty() or self.text_area.isEmpty()) return;
        const head = self.cursor();
        const row = @as(i32, @intCast(head.line)) - self.view.first_line;
        if (row < 0 or row >= self.rows) return;

        var maxw: i32 = 60;
        for (self.comp.items) |it| {
            const w = self.runeW(it.label) + self.runeW(it.detail) + 24;
            if (w > maxw) maxw = w;
        }
        const rows: i32 = @intCast(@min(self.comp.items.len, self.comp.max_rows));
        const w = @min(maxw, @max(self.area.w - 8, 48));
        const h = rows * self.line_h + 4;
        const y_below = self.text_area.y + row * self.line_h + self.line_h + 1;
        var x = self.text_area.x + self.colToX(buf.line(head.line), head.col) - self.view.hscroll;
        if (x + w > self.area.right()) x = self.area.right() - w - 2;
        x = @max(x, self.area.x + 2);
        var y = y_below;
        if (y + h > self.area.bottom()) y = y_below - h - self.line_h - 2;
        y = @max(y, self.area.y + 2);
        const box = gfx.Rect.init(x, y, w, h);
        c.fill(box.offset(2, 2), th.shadow);
        c.fill(box, th.bg_popup);
        c.frame(box, th.border_focus);

        var i: i32 = 0;
        while (i < rows) : (i += 1) {
            const idx: usize = @intCast(i);
            const ry = box.y + 2 + i * self.line_h;
            if (idx == self.comp.sel) {
                c.fill(gfx.Rect.init(box.x + 1, ry, box.w - 2, self.line_h), th.bg_select);
            }
            const it = self.comp.items[idx];
            c.text(box.x + 6, ry + 2, it.label, th.text, opt);
            if (it.detail.len > 0) {
                const dw = self.runeW(it.detail);
                if (dw + 12 < box.w) c.text(box.right() - 6 - dw, ry + 2, it.detail, th.text_dim, opt);
            }
        }
    }

    fn drawHover(self: *Editor, c: gfx.Canvas, th: theme_mod.Theme, opt: gfx.TextOpt) void {
        if (!self.hover.open or self.hover.text.len == 0) return;
        if (self.area.isEmpty()) return;
        var line_count: i32 = 0;
        var maxw: i32 = 0;
        var it = std.mem.splitScalar(u8, self.hover.text, '\n');
        while (it.next()) |ln| {
            line_count += 1;
            maxw = @max(maxw, self.runeW(ln));
            if (line_count >= 12) break;
        }
        if (line_count == 0) return;
        const w = @min(maxw + 12, @max(self.area.w - 8, 48));
        const h = line_count * self.line_h + 8;
        var x = self.area.x + 24;
        var y = self.area.y + 24;
        const row = @as(i32, @intCast(self.hover.at.line)) - self.view.first_line;
        if (row >= 0 and row < self.rows) {
            y = self.text_area.y + row * self.line_h + self.line_h + 2;
        }
        if (x + w > self.area.right()) x = self.area.right() - w - 2;
        if (y + h > self.area.bottom()) y = self.area.bottom() - h - 2;
        x = @max(x, self.area.x + 2);
        y = @max(y, self.area.y + 2);
        const box = gfx.Rect.init(x, y, w, h);
        c.fill(box.offset(2, 2), th.shadow);
        c.fill(box, th.bg_popup);
        c.frame(box, th.border);
        var ly: i32 = box.y + 4;
        var idx: i32 = 0;
        var lines = std.mem.splitScalar(u8, self.hover.text, '\n');
        while (lines.next()) |text| {
            if (idx >= 12) break;
            c.text(box.x + 6, ly, text, th.text, opt);
            ly += self.line_h;
            idx += 1;
        }
    }
};

// ---------------------------------------------------------------------------
// Free helpers
// ---------------------------------------------------------------------------

fn digitsOf(n: u32) i32 {
    var d: i32 = 1;
    var v = n;
    while (v >= 10) : (v /= 10) d += 1;
    return d;
}

fn spanLess(_: void, a: Span, b: Span) bool {
    if (a.line != b.line) return a.line < b.line;
    return a.col < b.col;
}

fn runeCount(s: []const u8) i32 {
    var n: i32 = 0;
    var i: usize = 0;
    while (i < s.len) {
        const l = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        i += @min(l, s.len - i);
        n += 1;
    }
    return n;
}

fn leadingSpaces(line: []const u8) u32 {
    var i: u32 = 0;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    return i;
}

fn prevBoundary(line: []const u8, col: u32) u32 {
    var c = @min(col, line.len);
    if (c == 0) return 0;
    c -= 1;
    while (c > 0 and (line[c] & 0xC0) == 0x80) c -= 1;
    return c;
}

fn nextBoundary(line: []const u8, col: u32) u32 {
    var c = @min(col, line.len);
    if (c >= line.len) return @intCast(line.len);
    const l = std.unicode.utf8ByteSequenceLength(line[c]) catch 1;
    c += @min(l, line.len - c);
    return c;
}

fn wordLeft(line: []const u8, col: u32) u32 {
    var c = @min(col, line.len);
    while (c > 0 and (line[c - 1] == ' ' or line[c - 1] == '\t')) c -= 1;
    while (c > 0 and Buffer.isWordChar(line[c - 1])) c -= 1;
    if (c == col and c > 0) c -= 1;
    return c;
}

fn wordRight(line: []const u8, col: u32) u32 {
    var c = @min(col, line.len);
    while (c < line.len and Buffer.isWordChar(line[c])) c += 1;
    while (c < line.len and (line[c] == ' ' or line[c] == '\t')) c += 1;
    if (c == col and c < line.len) c += 1;
    return c;
}

fn pairClose(ch: u8) u8 {
    return switch (ch) {
        '(' => ')',
        '[' => ']',
        '{' => '}',
        '"' => '"',
        else => 0,
    };
}

fn isCloser(ch: u8) bool {
    return ch == ')' or ch == ']' or ch == '}' or ch == '"';
}

/// Position reached after inserting `text` at `from` (`'\n'` splits lines).
fn advancePos(from: Pos, text: []const u8) Pos {
    var p = from;
    for (text) |ch| {
        if (ch == '\n') {
            p.line += 1;
            p.col = 0;
        } else {
            p.col += 1;
        }
    }
    return p;
}

/// Copy of `[from, to)` from the document.
fn sliceDoc(alloc: std.mem.Allocator, buf: *const Buffer, from: Pos, to: Pos) ![]u8 {
    const pair = Pos.order(buf.clamp(from), buf.clamp(to));
    const a = buf.offsetOf(pair[0]);
    const b = buf.offsetOf(pair[1]);
    const text = try buf.textAlloc(alloc);
    defer alloc.free(text);
    const hi = @min(b, text.len);
    const lo = @min(a, hi);
    return try alloc.dupe(u8, text[lo..hi]);
}

/// Insertion text with the current line's indentation reproduced after every
/// newline (plus one extra level when `{` precedes the caret).
fn autoIndent(sa: std.mem.Allocator, buf: *const Buffer, cur: Cursor, text: []const u8, tw: u32) ![]const u8 {
    if (std.mem.indexOfScalar(u8, text, '\n') == null) return text;
    const line = buf.line(cur.head.line);
    const lead = leadingSpaces(line);
    const base = line[0..@min(lead, cur.head.col)];
    var extra: []const u8 = "";
    if (text.len == 1 and text[0] == '\n' and cur.head.col > 0 and
        cur.head.col <= line.len and line[cur.head.col - 1] == '{')
    {
        var b = std.ArrayList(u8).init(sa);
        try b.appendNTimes(' ', tw);
        extra = try b.toOwnedSlice();
    }
    var out = std.ArrayList(u8).init(sa);
    for (text) |ch| {
        try out.append(ch);
        if (ch == '\n') {
            try out.appendSlice(base);
            try out.appendSlice(extra);
        }
    }
    return out.toOwnedSlice();
}

/// Edit that removes exactly line `ln` (joining its neighbours when last).
fn deleteLineEdit(buf: *const Buffer, ln: u32) Edit {
    const last = buf.lineCount() - 1;
    if (ln < last) {
        return .{ .from = .{ .line = ln, .col = 0 }, .to = .{ .line = ln + 1, .col = 0 }, .text = "" };
    }
    if (ln > 0) {
        return .{
            .from = .{ .line = ln - 1, .col = buf.lineLen(ln - 1) },
            .to = .{ .line = ln, .col = buf.lineLen(ln) },
            .text = "",
        };
    }
    return .{ .from = .{ .line = 0, .col = 0 }, .to = .{ .line = 0, .col = buf.lineLen(0) }, .text = "" };
}

/// Small downward-pointing (expanded) or right-pointing (collapsed) triangle.
fn drawFoldMarker(c: gfx.Canvas, x: i32, y: i32, expanded: bool, color: gfx.Color) void {
    if (expanded) {
        var r: i32 = 0;
        while (r < 3) : (r += 1) {
            c.fill(gfx.Rect.init(x + r, y + r, 5 - 2 * r, 1), color);
        }
    } else {
        var r: i32 = 0;
        while (r < 3) : (r += 1) {
            c.fill(gfx.Rect.init(x + r, y + r, 2, 1), color);
        }
        c.fill(gfx.Rect.init(x, y - 2, 2, 5), color);
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn evText(s: []const u8) platform.Event {
    return .{ .text = s };
}

fn evKey(key: platform.Key, mods: platform.Modifiers) platform.Event {
    return .{ .key_down = .{ .key = key, .mods = mods } };
}

fn evChar(ch: u8, mods: platform.Modifiers) platform.Event {
    return .{ .key_char = .{ .ch = ch, .mods = mods } };
}

fn newEditorWith(arena: *std.heap.ArenaAllocator, text: []const u8) !struct { ed: *Editor, buf: *Buffer } {
    const alloc = arena.allocator();
    const b = try alloc.create(Buffer);
    b.* = try Buffer.fromText(alloc, "", text);
    const ed = try alloc.create(Editor);
    ed.* = try Editor.init(alloc);
    ed.setBuffer(b);
    return .{ .ed = ed, .buf = b };
}

test "typing text moves the caret and marks the buffer dirty" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try newEditorWith(&arena, "");
    const ed = t.ed;
    const b = t.buf;

    var act = try ed.handleEvent(evText("f"), b, null);
    try testing.expect(act == .changed);
    _ = try ed.handleEvent(evText("n"), b, null);
    _ = try ed.handleEvent(evText(" "), b, null);
    try testing.expectEqualStrings("fn ", b.line(0));
    try testing.expect(ed.cursor().eql(.{ .line = 0, .col = 3 }));
    try testing.expect(b.dirty);
    // Undo steps back one keystroke at a time, then stops at the empty document.
    act = try ed.handleEvent(evChar('z', .{ .ctrl = true }), b, null); // Ctrl+Z
    try testing.expect(act == .changed);
    try testing.expectEqualStrings("fn", b.line(0));
    _ = try ed.handleEvent(evChar('z', .{ .ctrl = true }), b, null);
    _ = try ed.handleEvent(evChar('z', .{ .ctrl = true }), b, null);
    try testing.expectEqualStrings("", b.line(0));
    try testing.expect(ed.cursor().eql(.{ .line = 0, .col = 0 }));
    // Ctrl+Shift+Z redoes.
    act = try ed.handleEvent(evChar('z', .{ .ctrl = true, .shift = true }), b, null);
    try testing.expect(act == .changed);
    try testing.expectEqualStrings("f", b.line(0));
}

test "enter keeps indentation and adds a level after a brace" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try newEditorWith(&arena, "fn main() {");
    const ed = t.ed;
    const b = t.buf;
    ed.setCursor(b, .{ .line = 0, .col = 12 });
    const act = try ed.handleEvent(evKey(.enter, .{}), b, null);
    try testing.expect(act == .changed);
    try testing.expectEqual(@as(u32, 2), b.lineCount());
    try testing.expectEqualStrings("    ", b.line(1));
    try testing.expect(ed.cursor().eql(.{ .line = 1, .col = 4 }));

    // A line that is already indented keeps its own indentation.
    const t2 = try newEditorWith(&arena, "    let a = 1;");
    const ed2 = t2.ed;
    const b2 = t2.buf;
    ed2.setCursor(b2, .{ .line = 0, .col = 14 });
    _ = try ed2.handleEvent(evKey(.enter, .{}), b2, null);
    try testing.expectEqualStrings("    ", b2.line(1));
    try testing.expect(ed2.cursor().eql(.{ .line = 1, .col = 4 }));
}

test "tab indents and shift+tab outdents a multi-line selection" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try newEditorWith(&arena, "a\nb\nc");
    const ed = t.ed;
    const b = t.buf;
    ed.setCursor(b, .{ .line = 0, .col = 0 });
    _ = try ed.handleEvent(evKey(.down, .{ .shift = true }), b, null);
    _ = try ed.handleEvent(evKey(.down, .{ .shift = true }), b, null);
    _ = try ed.handleEvent(evKey(.end, .{ .shift = true }), b, null);
    _ = try ed.handleEvent(evKey(.tab, .{}), b, null);
    try testing.expectEqualStrings("    a", b.line(0));
    try testing.expectEqualStrings("    b", b.line(1));
    try testing.expectEqualStrings("    c", b.line(2));
    _ = try ed.handleEvent(evKey(.tab, .{ .shift = true }), b, null);
    try testing.expectEqualStrings("a", b.line(0));
    try testing.expectEqualStrings("b", b.line(1));
    try testing.expectEqualStrings("c", b.line(2));
    // One undo step per indent/outdent.
    try testing.expect(b.undo());
    try testing.expectEqualStrings("    a", b.line(0));
}

test "ctrl+/ toggles line comments over the selection" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try newEditorWith(&arena, "let a = 1;\nlet b = 2;");
    const ed = t.ed;
    const b = t.buf;
    _ = try ed.handleEvent(evChar('a', .{ .ctrl = true }), b, null); // Ctrl+A
    const act = try ed.handleEvent(evChar('/', .{ .ctrl = true }), b, null); // Ctrl+/
    try testing.expect(act == .changed);
    try testing.expectEqualStrings("// let a = 1;", b.line(0));
    try testing.expectEqualStrings("// let b = 2;", b.line(1));
    _ = try ed.handleEvent(evChar('/', .{ .ctrl = true }), b, null);
    try testing.expectEqualStrings("let a = 1;", b.line(0));
    try testing.expectEqualStrings("let b = 2;", b.line(1));
    // Indented code keeps its indentation in front of the comment.
    const t2 = try newEditorWith(&arena, "    x();");
    const ed2 = t2.ed;
    const b2 = t2.buf;
    ed2.setCursor(b2, .{ .line = 0, .col = 4 });
    _ = try ed2.handleEvent(evChar('/', .{ .ctrl = true }), b2, null);
    try testing.expectEqualStrings("    // x();", b2.line(0));
}

test "ctrl+D selects the word then the next occurrence (multi-cursor)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try newEditorWith(&arena, "foo bar foo");
    const ed = t.ed;
    const b = t.buf;
    ed.setCursor(b, .{ .line = 0, .col = 1 });
    _ = try ed.handleEvent(evChar('d', .{ .ctrl = true }), b, null); // Ctrl+D
    try testing.expectEqual(@as(usize, 1), ed.cursorCount());
    const c0 = ed.cursorAt(0);
    try testing.expectEqualStrings("foo", b.line(0)[c0.anchor.?.col..c0.head.col]);
    _ = try ed.handleEvent(evChar('d', .{ .ctrl = true }), b, null);
    try testing.expectEqual(@as(usize, 2), ed.cursorCount());
    const c1 = ed.cursorAt(0);
    try testing.expectEqual(@as(u32, 8), c1.anchor.?.col);
    try testing.expectEqual(@as(u32, 11), c1.head.col);
    // Typing replaces both selections in one undo step.
    _ = try ed.handleEvent(evText("X"), b, null);
    try testing.expectEqualStrings("X bar X", b.line(0));
    try testing.expectEqual(@as(usize, 2), ed.cursorCount());
    _ = try ed.handleEvent(evChar('z', .{ .ctrl = true }), b, null);
    try testing.expectEqualStrings("foo bar foo", b.line(0));

    // Ctrl+click adds a caret as well.
    ed.setCursor(b, .{ .line = 0, .col = 0 });
    ed.addCursorAt(b, .{ .line = 0, .col = 4 }, null);
    try testing.expectEqual(@as(usize, 2), ed.cursorCount());
}

test "completion popup accepts with enter and replaces the prefix" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try newEditorWith(&arena, "pri");
    const ed = t.ed;
    const b = t.buf;
    ed.setCursor(b, .{ .line = 0, .col = 3 });
    const items = [_]lang.Completion{
        .{ .label = "println", .kind = .fn_, .detail = "fn", .insert = "println" },
        .{ .label = "print", .kind = .fn_, .detail = "fn", .insert = "" },
    };
    ed.setCompletions(&items, .{ .line = 0, .col = 0 });
    try testing.expect(ed.completions().open);
    _ = try ed.handleEvent(evKey(.down, .{}), b, null);
    try testing.expectEqual(@as(usize, 1), ed.completions().sel);
    _ = try ed.handleEvent(evKey(.up, .{}), b, null);
    try testing.expectEqual(@as(usize, 0), ed.completions().sel);
    const act = try ed.handleEvent(evKey(.enter, .{}), b, null);
    try testing.expect(act == .changed);
    try testing.expectEqualStrings("println", b.line(0));
    try testing.expect(ed.cursor().eql(.{ .line = 0, .col = 7 }));
    try testing.expect(!ed.completions().open);

    // Esc closes the popup without inserting.
    ed.setCompletions(&items, .{ .line = 0, .col = 0 });
    _ = try ed.handleEvent(evKey(.esc, .{}), b, null);
    try testing.expect(!ed.completions().open);
    try testing.expectEqualStrings("println", b.line(0));
}

test "find next/prev walk the hits and select them" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try newEditorWith(&arena, "alpha beta\nalpha gamma alpha");
    const ed = t.ed;
    const b = t.buf;
    try ed.findState().setQuery("alpha");
    ed.updateSearch(b);
    try testing.expectEqual(@as(usize, 3), ed.findState().hits.items.len);
    ed.findNext(b);
    var c = ed.cursorAt(0);
    try testing.expect(c.anchor.?.eql(.{ .line = 0, .col = 0 }));
    try testing.expect(c.head.eql(.{ .line = 0, .col = 5 }));
    ed.findNext(b);
    c = ed.cursorAt(0);
    try testing.expect(c.anchor.?.eql(.{ .line = 1, .col = 0 }));
    ed.findPrev(b);
    c = ed.cursorAt(0);
    try testing.expect(c.anchor.?.eql(.{ .line = 0, .col = 0 }));

    // Case-insensitive by default, sensitive when asked.
    var t2 = try newEditorWith(&arena, "Foo foo");
    try t2.ed.findState().setQuery("foo");
    t2.ed.updateSearch(t2.buf);
    try testing.expectEqual(@as(usize, 2), t2.ed.findState().hits.items.len);
    t2.ed.findState().case_sensitive = true;
    t2.ed.updateSearch(t2.buf);
    try testing.expectEqual(@as(usize, 1), t2.ed.findState().hits.items.len);
}

test "delete line, duplicate line and move lines" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try newEditorWith(&arena, "one\ntwo\nthree");
    const ed = t.ed;
    const b = t.buf;

    // Alt+Up moves the caret's line above the previous one.
    ed.setCursor(b, .{ .line = 2, .col = 1 });
    const act = try ed.handleEvent(evKey(.up, .{ .alt = true }), b, null);
    try testing.expect(act == .changed);
    try testing.expectEqualStrings("one", b.line(0));
    try testing.expectEqualStrings("three", b.line(1));
    try testing.expectEqualStrings("two", b.line(2));
    try testing.expectEqual(@as(u32, 1), ed.cursor().line);

    // Alt+Down puts it back.
    _ = try ed.handleEvent(evKey(.down, .{ .alt = true }), b, null);
    try testing.expectEqualStrings("two", b.line(1));
    try testing.expectEqualStrings("three", b.line(2));
    try testing.expectEqual(@as(u32, 2), ed.cursor().line);

    // Shift+Alt+Down duplicates the line below itself.
    ed.setCursor(b, .{ .line = 0, .col = 1 });
    _ = try ed.handleEvent(evKey(.down, .{ .alt = true, .shift = true }), b, null);
    try testing.expectEqual(@as(u32, 4), b.lineCount());
    try testing.expectEqualStrings("one", b.line(0));
    try testing.expectEqualStrings("one", b.line(1));
    try testing.expectEqualStrings("two", b.line(2));
    try testing.expectEqual(@as(u32, 1), ed.cursor().line);

    // Ctrl+Shift+K removes the duplicated line again.
    _ = try ed.handleEvent(evChar('k', .{ .ctrl = true, .shift = true }), b, null);
    try testing.expectEqual(@as(u32, 3), b.lineCount());
    try testing.expectEqualStrings("one", b.line(0));
    try testing.expectEqualStrings("two", b.line(1));
    try testing.expectEqualStrings("three", b.line(2));

    // Deleting the last line keeps a valid document.
    ed.setCursor(b, .{ .line = 2, .col = 0 });
    _ = try ed.handleEvent(evChar('k', .{ .ctrl = true, .shift = true }), b, null);
    try testing.expectEqual(@as(u32, 2), b.lineCount());
    try testing.expectEqualStrings("two", b.line(1));
}

test "backspace walks out of indentation and joins lines" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try newEditorWith(&arena, "    ab\ncd");
    const ed = t.ed;
    const b = t.buf;
    ed.setCursor(b, .{ .line = 0, .col = 4 });
    _ = try ed.handleEvent(evKey(.backspace, .{}), b, null);
    try testing.expectEqualStrings("ab", b.line(0));
    try testing.expectEqual(@as(u32, 0), ed.cursor().col);
    ed.setCursor(b, .{ .line = 1, .col = 0 });
    _ = try ed.handleEvent(evKey(.backspace, .{}), b, null);
    try testing.expectEqual(@as(u32, 1), b.lineCount());
    try testing.expectEqualStrings("abcd", b.line(0));
    try testing.expect(ed.cursor().eql(.{ .line = 0, .col = 2 }));
}

test "smart home and ctrl+end" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try newEditorWith(&arena, "    indented\nnext");
    const ed = t.ed;
    const b = t.buf;
    ed.setCursor(b, .{ .line = 0, .col = 6 });
    _ = try ed.handleEvent(evKey(.home, .{}), b, null);
    try testing.expectEqual(@as(u32, 4), ed.cursor().col); // first non-blank
    _ = try ed.handleEvent(evKey(.home, .{}), b, null);
    try testing.expectEqual(@as(u32, 0), ed.cursor().col); // then column 0
    _ = try ed.handleEvent(evKey(.end, .{ .ctrl = true }), b, null);
    try testing.expect(ed.cursor().eql(.{ .line = 1, .col = 4 }));
    _ = try ed.handleEvent(evKey(.home, .{ .ctrl = true }), b, null);
    try testing.expect(ed.cursor().eql(.{ .line = 0, .col = 0 }));
}

test "bracket pairing, wrapping and type-over" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try newEditorWith(&arena, "");
    const ed = t.ed;
    const b = t.buf;
    _ = try ed.handleEvent(evText("("), b, null);
    try testing.expectEqualStrings("()", b.line(0));
    try testing.expect(ed.cursor().eql(.{ .line = 0, .col = 1 }));
    _ = try ed.handleEvent(evText(")"), b, null); // type over, no "())"
    try testing.expectEqualStrings("()", b.line(0));
    try testing.expect(ed.cursor().eql(.{ .line = 0, .col = 2 }));

    // Typing an opening bracket with a selection wraps it.
    const t2 = try newEditorWith(&arena, "abc");
    const ed2 = t2.ed;
    const b2 = t2.buf;
    ed2.selectAll(b2);
    _ = try ed2.handleEvent(evText("("), b2, null);
    try testing.expectEqualStrings("(abc)", b2.line(0));
}

test "drawing paints gutter, current line, selection and syntax colours" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try newEditorWith(&arena, "fn main() {\n    let x = 1;\n}\n");
    const ed = t.ed;
    const b = t.buf;
    ed.selectAll(b);

    const th = theme_mod.Theme.dark();
    const spans = [_]lang.HlSpan{
        .{ .line = 0, .col = 0, .len = 2, .kind = .keyword },
        .{ .line = 0, .col = 3, .len = 4, .kind = .@"fn" },
        .{ .line = 1, .col = 4, .len = 3, .kind = .keyword },
    };
    const diags = [_]lang.Diag{
        .{ .severity = .err, .code = "E0201", .line = 1, .col = 12, .len = 1, .message = "bad" },
    };
    const folds = [_]lang.FoldRange{.{ .start_line = 0, .end_line = 2 }};
    const analysis = lang.Analysis{
        .diags = @constCast(&diags),
        .hl = @constCast(&spans),
        .symbols = @constCast(&[_]lang.Symbol{}),
        .folds = @constCast(&folds),
    };

    var s = try gfx.Surface.init(arena.allocator(), 400, 120);
    const c = s.canvas();
    ed.draw(c, gfx.Rect.init(0, 0, 400, 120), th, b, &analysis);

    const bg = th.bg;
    var non_bg: usize = 0;
    var selection_px: usize = 0;
    var gutter_px: usize = 0;
    var keyword_px: usize = 0;
    var err_px: usize = 0;
    var y: i32 = 0;
    while (y < 120) : (y += 1) {
        var x: i32 = 0;
        while (x < 400) : (x += 1) {
            const px = s.at(x, y);
            if (!gfx.Color.eql(px, bg)) non_bg += 1;
            if (gfx.Color.eql(px, th.selection) or gfx.Color.eql(px, th.selection_inactive)) selection_px += 1;
            if (gfx.Color.eql(px, th.bg_gutter)) gutter_px += 1;
            if (gfx.Color.eql(px, th.syn_keyword)) keyword_px += 1;
            if (gfx.Color.eql(px, th.err)) err_px += 1;
        }
    }
    try testing.expect(non_bg > 500);
    try testing.expect(gutter_px > 100);
    try testing.expect(selection_px > 100);
    try testing.expect(keyword_px > 0);
    try testing.expect(err_px > 0);
    // The caret is drawn too.
    var cursor_px: usize = 0;
    y = 0;
    while (y < 120) : (y += 1) {
        var x: i32 = 0;
        while (x < 400) : (x += 1) {
            if (gfx.Color.eql(s.at(x, y), th.cursor)) cursor_px += 1;
        }
    }
    try testing.expect(cursor_px > 0);
    // Sanity: it renders a valid PNG.
    const png = try s.writePngBytes(arena.allocator());
    try testing.expect(png.len > 128);
}

test "hover popup and 10k-line scrolling stay bounded" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Build a 10k line document.
    var text = std.ArrayList(u8).init(alloc);
    var i: usize = 0;
    while (i < 10_000) : (i += 1) {
        try text.writer().print("line {d}\n", .{i});
    }
    const b = try alloc.create(Buffer);
    b.* = try Buffer.fromText(alloc, "", text.items);
    const ed = try alloc.create(Editor);
    ed.* = try Editor.init(alloc);
    ed.setBuffer(b);
    try testing.expectEqual(@as(u32, 10_001), b.lineCount());

    var s = try gfx.Surface.init(alloc, 320, 100);
    const th = theme_mod.Theme.dark();
    const c = s.canvas();
    const area = gfx.Rect.init(0, 0, 320, 100);
    ed.draw(c, area, th, b, null);
    try testing.expectEqual(@as(i32, 0), ed.view.first_line);
    ed.scrollBy(b, 5000);
    try testing.expectEqual(@as(i32, 5000), ed.view.first_line);
    ed.draw(c, area, th, b, null);
    try testing.expectEqual(@as(i32, 5000), ed.view.first_line);
    ed.scrollToLine(b, 999_999);
    const rows = ed.visibleRows(area.h);
    try testing.expectEqual(@as(i32, 10_001) - rows, ed.view.first_line);
    ed.draw(c, area, th, b, null);

    ed.setCursor(b, .{ .line = 5000, .col = 5 });
    ed.setHover("hover text\nsecond line", .{ .line = 5000, .col = 5 });
    ed.draw(c, area, th, b, null);
    var popup_px: usize = 0;
    var y: i32 = 0;
    while (y < 100) : (y += 1) {
        var x: i32 = 0;
        while (x < 320) : (x += 1) {
            if (gfx.Color.eql(s.at(x, y), th.bg_popup)) popup_px += 1;
        }
    }
    try testing.expect(popup_px > 50);
    ed.clearHover();
    try testing.expect(!ed.hoverState().open);
}
