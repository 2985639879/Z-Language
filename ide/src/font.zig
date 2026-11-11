//! Embedded bitmap font for the Z IDE.
//!
//! The IDE renders text through `gfx.Canvas`; the offscreen backend (screenshots
//! and scripted UI tests) and — as a fallback — the Win32 backend use this
//! compact 5x7 cell font. The Win32 backend may additionally draw real system
//! fonts, but the layout math here is the canonical one, so the UI looks
//! identical on both backends.
//!
//! Glyph model: each glyph is 7 rows of 5 bits (MSB = leftmost column). Cell
//! advance is 6 columns (5 + 1 spacing) per `scale` unit.
//!
//! OWNER: ui-core.
//!
//! SECURITY/SAFETY: no allocation, no I/O. Unknown code points fall back to a
//! hollow box so CJK/emoji never corrupt layout.

const std = @import("std");

pub const glyph_w: u8 = 5;
pub const glyph_h: u8 = 7;
pub const advance_cols: u8 = 6;

/// One glyph: 7 rows, 5 bits each (bit 4 = leftmost).
pub const Glyph = struct {
    rows: [glyph_h]u8,
};

pub const blank = Glyph{ .rows = .{ 0, 0, 0, 0, 0, 0, 0 } };
pub const box = Glyph{
    .rows = .{ 0b11111, 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b11111 },
};

/// Look up a glyph. ASCII 32..126 come from the table; everything else gets a
/// box (CJK) or blank (control characters).
pub fn glyph(cp: u21) Glyph {
    if (cp < 32) return blank;
    if (cp > 126) return box;
    return table[cp - 32];
}

pub fn glyphWidth(scale: u8, bold: bool) i32 {
    _ = bold;
    return @as(i32, glyph_w) * @as(i32, @max(1, scale));
}

pub fn glyphHeight(scale: u8) i32 {
    return @as(i32, glyph_h) * @as(i32, @max(1, scale));
}

/// Horizontal cell advance in pixels.
pub fn advance(scale: u8, bold: bool) i32 {
    _ = bold;
    return @as(i32, advance_cols) * @as(i32, @max(1, scale));
}

/// Is the glyph pixel at (x, y) — in device pixels — set?
pub fn pixel(g: Glyph, x: i32, y: i32, scale: u8, bold: bool) bool {
    const s: i32 = @max(1, scale);
    const gx = @divTrunc(x, s);
    const gy = @divTrunc(y, s);
    if (gx < 0 or gy < 0 or gx >= glyph_w or gy >= glyph_h) return false;
    const row = g.rows[@intCast(gy)];
    const bit: u3 = @intCast(glyph_w - 1 - @as(u8, @intCast(gx)));
    if ((row >> bit) & 1 == 1) return true;
    if (bold and gx + 1 < glyph_w) {
        const bit2: u3 = @intCast(glyph_w - 2 - @as(u8, @intCast(gx)));
        return ((row >> bit2) & 1) == 1 and @mod(x, s) == s - 1;
    }
    return false;
}

/// Pixel width of a UTF-8 string.
pub fn textWidth(s: []const u8, scale: u8, bold: bool) i32 {
    var n: i32 = 0;
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        i += @min(len, s.len - i);
        n += 1;
    }
    return n * advance(scale, bold);
}

// ---------------------------------------------------------------------------
// Glyph table, ASCII 32..126 (95 entries, 5x7, LSB row order top->bottom).
// ---------------------------------------------------------------------------

const table = [_]Glyph{
    // 32 ' '
    .{ .rows = .{ 0, 0, 0, 0, 0, 0, 0 } },
    // 33 '!'
    .{ .rows = .{ 0b00100, 0b00100, 0b00100, 0b00100, 0b00100, 0, 0b00100 } },
    // 34 '"'
    .{ .rows = .{ 0b01010, 0b01010, 0, 0, 0, 0, 0 } },
    // 35 '#'
    .{ .rows = .{ 0b01010, 0b11111, 0b01010, 0b01010, 0b11111, 0b01010, 0 } },
    // 36 '$'
    .{ .rows = .{ 0b00100, 0b01111, 0b10100, 0b01110, 0b00101, 0b11110, 0b00100 } },
    // 37 '%'
    .{ .rows = .{ 0b11001, 0b11010, 0b00100, 0b01000, 0b01011, 0b10011, 0 } },
    // 38 '&'
    .{ .rows = .{ 0b01100, 0b10010, 0b10100, 0b01000, 0b10101, 0b10010, 0b01101 } },
    // 39 '\''
    .{ .rows = .{ 0b00100, 0b00100, 0, 0, 0, 0, 0 } },
    // 40 '('
    .{ .rows = .{ 0b00010, 0b00100, 0b01000, 0b01000, 0b01000, 0b00100, 0b00010 } },
    // 41 ')'
    .{ .rows = .{ 0b01000, 0b00100, 0b00010, 0b00010, 0b00010, 0b00100, 0b01000 } },
    // 42 '*'
    .{ .rows = .{ 0, 0b00100, 0b10101, 0b01110, 0b10101, 0b00100, 0 } },
    // 43 '+'
    .{ .rows = .{ 0, 0b00100, 0b00100, 0b11111, 0b00100, 0b00100, 0 } },
    // 44 ','
    .{ .rows = .{ 0, 0, 0, 0, 0b00110, 0b00100, 0b01000 } },
    // 45 '-'
    .{ .rows = .{ 0, 0, 0, 0b11111, 0, 0, 0 } },
    // 46 '.'
    .{ .rows = .{ 0, 0, 0, 0, 0, 0b00110, 0b00110 } },
    // 47 '/'
    .{ .rows = .{ 0b00001, 0b00010, 0b00100, 0b01000, 0b10000, 0, 0 } },
    // 48 '0'
    .{ .rows = .{ 0b01110, 0b10001, 0b10011, 0b10101, 0b11001, 0b10001, 0b01110 } },
    // 49 '1'
    .{ .rows = .{ 0b00100, 0b01100, 0b00100, 0b00100, 0b00100, 0b00100, 0b01110 } },
    // 50 '2'
    .{ .rows = .{ 0b01110, 0b10001, 0b00001, 0b00110, 0b01000, 0b10000, 0b11111 } },
    // 51 '3'
    .{ .rows = .{ 0b11111, 0b00010, 0b00100, 0b00010, 0b00001, 0b10001, 0b01110 } },
    // 52 '4'
    .{ .rows = .{ 0b00010, 0b00110, 0b01010, 0b10010, 0b11111, 0b00010, 0b00010 } },
    // 53 '5'
    .{ .rows = .{ 0b11111, 0b10000, 0b11110, 0b00001, 0b00001, 0b10001, 0b01110 } },
    // 54 '6'
    .{ .rows = .{ 0b00110, 0b01000, 0b10000, 0b11110, 0b10001, 0b10001, 0b01110 } },
    // 55 '7'
    .{ .rows = .{ 0b11111, 0b00001, 0b00010, 0b00100, 0b01000, 0b01000, 0b01000 } },
    // 56 '8'
    .{ .rows = .{ 0b01110, 0b10001, 0b10001, 0b01110, 0b10001, 0b10001, 0b01110 } },
    // 57 '9'
    .{ .rows = .{ 0b01110, 0b10001, 0b10001, 0b01111, 0b00001, 0b00010, 0b01100 } },
    // 58 ':'
    .{ .rows = .{ 0, 0b00110, 0b00110, 0, 0b00110, 0b00110, 0 } },
    // 59 ';'
    .{ .rows = .{ 0, 0b00110, 0b00110, 0, 0b00110, 0b00100, 0b01000 } },
    // 60 '<'
    .{ .rows = .{ 0b00010, 0b00100, 0b01000, 0b10000, 0b01000, 0b00100, 0b00010 } },
    // 61 '='
    .{ .rows = .{ 0, 0, 0b11111, 0, 0b11111, 0, 0 } },
    // 62 '>'
    .{ .rows = .{ 0b01000, 0b00100, 0b00010, 0b00001, 0b00010, 0b00100, 0b01000 } },
    // 63 '?'
    .{ .rows = .{ 0b01110, 0b10001, 0b00001, 0b00110, 0b00100, 0, 0b00100 } },
    // 64 '@'
    .{ .rows = .{ 0b01110, 0b10001, 0b10111, 0b10101, 0b10111, 0b10000, 0b01110 } },
    // 65 'A'
    .{ .rows = .{ 0b01110, 0b10001, 0b10001, 0b11111, 0b10001, 0b10001, 0b10001 } },
    // 66 'B'
    .{ .rows = .{ 0b11110, 0b10001, 0b10001, 0b11110, 0b10001, 0b10001, 0b11110 } },
    // 67 'C'
    .{ .rows = .{ 0b01110, 0b10001, 0b10000, 0b10000, 0b10000, 0b10001, 0b01110 } },
    // 68 'D'
    .{ .rows = .{ 0b11100, 0b10010, 0b10001, 0b10001, 0b10001, 0b10010, 0b11100 } },
    // 69 'E'
    .{ .rows = .{ 0b11111, 0b10000, 0b10000, 0b11110, 0b10000, 0b10000, 0b11111 } },
    // 70 'F'
    .{ .rows = .{ 0b11111, 0b10000, 0b10000, 0b11110, 0b10000, 0b10000, 0b10000 } },
    // 71 'G'
    .{ .rows = .{ 0b01110, 0b10001, 0b10000, 0b10111, 0b10001, 0b10001, 0b01111 } },
    // 72 'H'
    .{ .rows = .{ 0b10001, 0b10001, 0b10001, 0b11111, 0b10001, 0b10001, 0b10001 } },
    // 73 'I'
    .{ .rows = .{ 0b01110, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100, 0b01110 } },
    // 74 'J'
    .{ .rows = .{ 0b00111, 0b00010, 0b00010, 0b00010, 0b00010, 0b10010, 0b01100 } },
    // 75 'K'
    .{ .rows = .{ 0b10001, 0b10010, 0b10100, 0b11000, 0b10100, 0b10010, 0b10001 } },
    // 76 'L'
    .{ .rows = .{ 0b10000, 0b10000, 0b10000, 0b10000, 0b10000, 0b10000, 0b11111 } },
    // 77 'M'
    .{ .rows = .{ 0b10001, 0b11011, 0b10101, 0b10101, 0b10001, 0b10001, 0b10001 } },
    // 78 'N'
    .{ .rows = .{ 0b10001, 0b11001, 0b10101, 0b10011, 0b10001, 0b10001, 0b10001 } },
    // 79 'O'
    .{ .rows = .{ 0b01110, 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b01110 } },
    // 80 'P'
    .{ .rows = .{ 0b11110, 0b10001, 0b10001, 0b11110, 0b10000, 0b10000, 0b10000 } },
    // 81 'Q'
    .{ .rows = .{ 0b01110, 0b10001, 0b10001, 0b10001, 0b10101, 0b10010, 0b01101 } },
    // 82 'R'
    .{ .rows = .{ 0b11110, 0b10001, 0b10001, 0b11110, 0b10100, 0b10010, 0b10001 } },
    // 83 'S'
    .{ .rows = .{ 0b01111, 0b10000, 0b10000, 0b01110, 0b00001, 0b00001, 0b11110 } },
    // 84 'T'
    .{ .rows = .{ 0b11111, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100 } },
    // 85 'U'
    .{ .rows = .{ 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b01110 } },
    // 86 'V'
    .{ .rows = .{ 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b01010, 0b00100 } },
    // 87 'W'
    .{ .rows = .{ 0b10001, 0b10001, 0b10001, 0b10101, 0b10101, 0b11011, 0b10001 } },
    // 88 'X'
    .{ .rows = .{ 0b10001, 0b10001, 0b01010, 0b00100, 0b01010, 0b10001, 0b10001 } },
    // 89 'Y'
    .{ .rows = .{ 0b10001, 0b10001, 0b01010, 0b00100, 0b00100, 0b00100, 0b00100 } },
    // 90 'Z'
    .{ .rows = .{ 0b11111, 0b00001, 0b00010, 0b00100, 0b01000, 0b10000, 0b11111 } },
    // 91 '['
    .{ .rows = .{ 0b01110, 0b01000, 0b01000, 0b01000, 0b01000, 0b01000, 0b01110 } },
    // 92 '\\'
    .{ .rows = .{ 0b10000, 0b01000, 0b00100, 0b00010, 0b00001, 0, 0 } },
    // 93 ']'
    .{ .rows = .{ 0b01110, 0b00010, 0b00010, 0b00010, 0b00010, 0b00010, 0b01110 } },
    // 94 '^'
    .{ .rows = .{ 0b00100, 0b01010, 0b10001, 0, 0, 0, 0 } },
    // 95 '_'
    .{ .rows = .{ 0, 0, 0, 0, 0, 0, 0b11111 } },
    // 96 '`'
    .{ .rows = .{ 0b01000, 0b00100, 0, 0, 0, 0, 0 } },
    // 97 'a'
    .{ .rows = .{ 0, 0, 0b01110, 0b00001, 0b01111, 0b10001, 0b01111 } },
    // 98 'b'
    .{ .rows = .{ 0b10000, 0b10000, 0b10110, 0b11001, 0b10001, 0b10001, 0b11110 } },
    // 99 'c'
    .{ .rows = .{ 0, 0, 0b01110, 0b10000, 0b10000, 0b10001, 0b01110 } },
    // 100 'd'
    .{ .rows = .{ 0b00001, 0b00001, 0b01101, 0b10011, 0b10001, 0b10001, 0b01111 } },
    // 101 'e'
    .{ .rows = .{ 0, 0, 0b01110, 0b10001, 0b11111, 0b10000, 0b01110 } },
    // 102 'f'
    .{ .rows = .{ 0b00110, 0b01001, 0b01000, 0b11100, 0b01000, 0b01000, 0b01000 } },
    // 103 'g'
    .{ .rows = .{ 0, 0b01111, 0b10001, 0b10001, 0b01111, 0b00001, 0b01110 } },
    // 104 'h'
    .{ .rows = .{ 0b10000, 0b10000, 0b10110, 0b11001, 0b10001, 0b10001, 0b10001 } },
    // 105 'i'
    .{ .rows = .{ 0b00100, 0, 0b01100, 0b00100, 0b00100, 0b00100, 0b01110 } },
    // 106 'j'
    .{ .rows = .{ 0b00010, 0, 0b00110, 0b00010, 0b00010, 0b10010, 0b01100 } },
    // 107 'k'
    .{ .rows = .{ 0b10000, 0b10000, 0b10010, 0b10100, 0b11000, 0b10100, 0b10010 } },
    // 108 'l'
    .{ .rows = .{ 0b01100, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100, 0b01110 } },
    // 109 'm'
    .{ .rows = .{ 0, 0, 0b11010, 0b10101, 0b10101, 0b10001, 0b10001 } },
    // 110 'n'
    .{ .rows = .{ 0, 0, 0b10110, 0b11001, 0b10001, 0b10001, 0b10001 } },
    // 111 'o'
    .{ .rows = .{ 0, 0, 0b01110, 0b10001, 0b10001, 0b10001, 0b01110 } },
    // 112 'p'
    .{ .rows = .{ 0, 0b11110, 0b10001, 0b10001, 0b11110, 0b10000, 0b10000 } },
    // 113 'q'
    .{ .rows = .{ 0, 0b01111, 0b10001, 0b10001, 0b01111, 0b00001, 0b00001 } },
    // 114 'r'
    .{ .rows = .{ 0, 0, 0b10110, 0b11001, 0b10000, 0b10000, 0b10000 } },
    // 115 's'
    .{ .rows = .{ 0, 0, 0b01110, 0b10000, 0b01110, 0b00001, 0b11110 } },
    // 116 't'
    .{ .rows = .{ 0b01000, 0b01000, 0b11100, 0b01000, 0b01000, 0b01001, 0b00110 } },
    // 117 'u'
    .{ .rows = .{ 0, 0, 0b10001, 0b10001, 0b10001, 0b10011, 0b01101 } },
    // 118 'v'
    .{ .rows = .{ 0, 0, 0b10001, 0b10001, 0b10001, 0b01010, 0b00100 } },
    // 119 'w'
    .{ .rows = .{ 0, 0, 0b10001, 0b10001, 0b10101, 0b10101, 0b01010 } },
    // 120 'x'
    .{ .rows = .{ 0, 0, 0b10001, 0b01010, 0b00100, 0b01010, 0b10001 } },
    // 121 'y'
    .{ .rows = .{ 0, 0b10001, 0b10001, 0b10001, 0b01111, 0b00001, 0b01110 } },
    // 122 'z'
    .{ .rows = .{ 0, 0, 0b11111, 0b00010, 0b00100, 0b01000, 0b11111 } },
    // 123 '{'
    .{ .rows = .{ 0b00010, 0b00100, 0b00100, 0b01000, 0b00100, 0b00100, 0b00010 } },
    // 124 '|'
    .{ .rows = .{ 0b00100, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100 } },
    // 125 '}'
    .{ .rows = .{ 0b01000, 0b00100, 0b00100, 0b00010, 0b00100, 0b00100, 0b01000 } },
    // 126 '~'
    .{ .rows = .{ 0b01101, 0b10110, 0, 0, 0, 0, 0 } },
};

test "glyph lookup and metrics" {
    try std.testing.expectEqual(@as(u8, 0b00100), glyph('!').rows[0]);
    try std.testing.expectEqual(box.rows[0], glyph(0x4e2d).rows[0]); // CJK -> box
    try std.testing.expectEqual(blank.rows[0], glyph(10).rows[0]);
    try std.testing.expectEqual(@as(i32, 5), glyphWidth(1, false));
    try std.testing.expectEqual(@as(i32, 7), glyphHeight(1));
    try std.testing.expectEqual(@as(i32, 12), advance(2, false));
    try std.testing.expectEqual(@as(i32, 18), textWidth("abc", 1, false));
    try std.testing.expect(pixel(glyph('A'), 1, 0, 1, false));
    try std.testing.expect(!pixel(glyph('A'), 0, 0, 1, false));
}

test "table covers full printable ascii" {
    var cp: u21 = 32;
    while (cp <= 126) : (cp += 1) {
        const g = glyph(cp);
        try std.testing.expect(g.rows.len == glyph_h);
    }
}
