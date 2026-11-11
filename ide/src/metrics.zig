//! Single source of truth for IDE metrics.
//!
//! Every chrome surface (menu bar, tab strip, panel headers, sidebar, status bar,
//! list rows) is laid out from this file so that heights, paddings, icon boxes and
//! text baselines line up on one 4px grid. Rule of thumb:
//!
//!   * **all** bars are `bar_h` tall — no 22/24/26 mix;
//!   * **all** list rows are `row_h` tall, text vertically centred by
//!     `textTop()`, never by a hand written `+5`;
//!   * horizontal padding is `pad` (8) or `pad_sm` (4), indents are multiples of
//!     `indent_w` (12), icons live in `icon` (12) boxes;
//!   * separators are 1px and sit on the last pixel of a bar (`bar_h - 1`).
//!
//! OWNER: Lead.

const std = @import("std");

/// Base grid: every spacing value should be a multiple of this.
pub const grid: i32 = 4;

/// Height of one line of the embedded 5x7 bitmap font at scale 1 (7px glyph +
/// 1px descender room). `gfx.Canvas.textHeight` returns the same value.
pub const text_h: i32 = 8;

/// Height of every horizontal bar: menu bar, tab strip, panel header, sidebar
/// header, status bar.
pub const bar_h: i32 = 24;

/// Height of a list row (tree, problems, output, palette rows).
pub const row_h: i32 = 20;

/// Compact row (breadcrumbs, secondary lists).
pub const compact_row_h: i32 = 16;

/// Editor breadcrumb strip.
pub const breadcrumb_h: i32 = 20;

/// Scrollbar track width.
pub const scrollbar_w: i32 = 8;

/// Standard horizontal padding.
pub const pad: i32 = 8;

/// Tight horizontal padding (inside rows, between icon and label).
pub const pad_sm: i32 = 4;

/// Vertical gap between stacked panels.
pub const gap: i32 = 8;

/// Icon box edge length (folder/file/status dots).
pub const icon: i32 = 12;

/// Tree indent per depth level.
pub const indent_w: i32 = 12;

/// Minimum interactive height for buttons in bars.
pub const button_h: i32 = 20;

/// Top coordinate that vertically centres `h`-tall text inside a box.
/// Use this instead of hand-written offsets so baselines always agree.
pub fn textTop(top: i32, box_h: i32, h: i32) i32 {
    return top + @divTrunc(box_h - h, 2);
}

/// Same, but for a canvas that knows the real text height (scale-aware).
pub fn textTopOf(c: anytype, top: i32, box_h: i32, opt: @import("gfx.zig").TextOpt) i32 {
    return textTop(top, box_h, c.textHeight(opt));
}

/// A vertically centred line box inside `r` (full width, `text_h` tall).
pub fn lineBox(r: @import("gfx.zig").Rect) @import("gfx.zig").Rect {
    return .init(r.x, textTop(r.y, r.h, text_h), r.w, text_h);
}

/// Height of the whole editor viewport given the chrome around it.
pub fn chromeHeight(sidebar: bool, panel: bool) i32 {
    _ = sidebar;
    _ = panel;
    return bar_h + breadcrumb_h; // menu bar + breadcrumbs
}

test "metrics stay on the 4px grid" {
    inline for (.{ grid, bar_h, row_h, compact_row_h, breadcrumb_h, scrollbar_w, pad, pad_sm, gap, icon, indent_w, button_h }) |v| {
        try std.testing.expectEqual(@as(i32, 0), @mod(v, grid));
    }
    try std.testing.expect(bar_h > row_h);
}

test "textTop centres on the pixel" {
    // 8px text inside a 24px bar -> 8px above (4px grid).
    try std.testing.expectEqual(@as(i32, 8), textTop(0, bar_h, text_h));
    // 8px text inside a 20px row -> 6px above.
    try std.testing.expectEqual(@as(i32, 6), textTop(0, row_h, text_h));
    // Odd remainders round down consistently (no jitter between rows).
    try std.testing.expectEqual(@as(i32, 12), textTop(10, 13, text_h));
}
