//! IDE theme: the full color palette used by every widget.
//!
//! Two built-in themes (`dark`, `light`) plus a `byName` lookup so
//! `z ide --theme light` works. A widget must never hardcode a color: it takes
//! a `Theme` and uses the semantic slots below.
//!
//! OWNER: Lead (contract). Add slots freely, but keep existing names stable.

const std = @import("std");
const gfx = @import("gfx.zig");
const Color = gfx.Color;

pub const Theme = struct {
    name: []const u8 = "dark",

    // ---- surfaces -------------------------------------------------------
    /// Editor / main background.
    bg: Color = Color.hex(0x1b1f27),
    /// Panels (explorer, problems, output).
    bg_panel: Color = Color.hex(0x151920),
    /// Widgets inside panels (input boxes, buttons).
    bg_widget: Color = Color.hex(0x232935),
    /// Hovered widget background.
    bg_hover: Color = Color.hex(0x2d3442),
    /// Selected row / active widget.
    bg_select: Color = Color.hex(0x2f4a72),
    /// Title / menu / tab strip background.
    bg_bar: Color = Color.hex(0x101419),
    /// Popup / palette background.
    bg_popup: Color = Color.hex(0x1e242e),
    /// Modal scrim.
    scrim: Color = Color.hex(0x000000).withAlpha(140),
    /// Current line highlight in the editor.
    bg_current_line: Color = Color.hex(0x222833),
    /// Editor gutter background.
    bg_gutter: Color = Color.hex(0x171b22),

    // ---- lines / borders ------------------------------------------------
    border: Color = Color.hex(0x2a313d),
    border_focus: Color = Color.hex(0x4c8dd6),
    divider: Color = Color.hex(0x2a313d),

    // ---- text -----------------------------------------------------------
    text: Color = Color.hex(0xd6dce5),
    text_dim: Color = Color.hex(0x8b95a5),
    text_faint: Color = Color.hex(0x5b6472),
    text_sel: Color = Color.hex(0xffffff),
    text_invert: Color = Color.hex(0x101419),

    // ---- accent / status ------------------------------------------------
    accent: Color = Color.hex(0x4c8dd6),
    accent_dim: Color = Color.hex(0x2f4a72),
    err: Color = Color.hex(0xe06c75),
    warn: Color = Color.hex(0xe5c07b),
    note: Color = Color.hex(0x56b6c2),
    ok: Color = Color.hex(0x8fc46b),

    // ---- editor specifics ----------------------------------------------
    gutter_text: Color = Color.hex(0x5b6472),
    gutter_text_active: Color = Color.hex(0xc8d0dc),
    selection: Color = Color.hex(0x2f4a72),
    selection_inactive: Color = Color.hex(0x2a3a52),
    cursor: Color = Color.hex(0xe6edf3),
    find_hit: Color = Color.hex(0x6b5320),
    find_hit_active: Color = Color.hex(0xb78a2c),
    bracket_match: Color = Color.hex(0x3c5a7a),
    indent_guide: Color = Color.hex(0x232a34),
    fold_marker: Color = Color.hex(0x8b95a5),

    // ---- syntax ---------------------------------------------------------
    syn_keyword: Color = Color.hex(0xc678dd),
    syn_type: Color = Color.hex(0x61afef),
    syn_fn: Color = Color.hex(0x98c379),
    syn_var: Color = Color.hex(0xd6dce5),
    syn_field: Color = Color.hex(0xe5c07b),
    syn_str: Color = Color.hex(0xc3e88d),
    syn_num: Color = Color.hex(0xd19a66),
    syn_comment: Color = Color.hex(0x6b7480),
    syn_doc: Color = Color.hex(0x7fa650),
    syn_punct: Color = Color.hex(0x9aa4b2),
    syn_builtin: Color = Color.hex(0x56b6c2),
    syn_attr: Color = Color.hex(0xe5c07b),

    // ---- misc -----------------------------------------------------------
    toast_bg: Color = Color.hex(0x273040),
    shadow: Color = Color.hex(0x000000).withAlpha(110),
    scrollbar: Color = Color.hex(0x3a4352),
    scrollbar_hover: Color = Color.hex(0x4c5668),

    pub fn dark() Theme {
        return .{};
    }

    pub fn light() Theme {
        return .{
            .name = "light",
            .bg = Color.hex(0xffffff),
            .bg_panel = Color.hex(0xf2f4f7),
            .bg_widget = Color.hex(0xe8ecf1),
            .bg_hover = Color.hex(0xdde3ea),
            .bg_select = Color.hex(0xcfe0f7),
            .bg_bar = Color.hex(0xe4e9f0),
            .bg_popup = Color.hex(0xffffff),
            .scrim = Color.hex(0x33404f).withAlpha(60),
            .bg_current_line = Color.hex(0xf3f6fa),
            .bg_gutter = Color.hex(0xf2f4f7),
            .border = Color.hex(0xc8d0da),
            .border_focus = Color.hex(0x2f6fb0),
            .divider = Color.hex(0xd4dae2),
            .text = Color.hex(0x1f2733),
            .text_dim = Color.hex(0x5c6673),
            .text_faint = Color.hex(0x8b95a5),
            .text_sel = Color.hex(0x101419),
            .text_invert = Color.hex(0xffffff),
            .accent = Color.hex(0x2f6fb0),
            .accent_dim = Color.hex(0xa8c6e8),
            .err = Color.hex(0xc0392b),
            .warn = Color.hex(0x9a6b00),
            .note = Color.hex(0x0f7b8a),
            .ok = Color.hex(0x3f7a2e),
            .gutter_text = Color.hex(0x99a3b0),
            .gutter_text_active = Color.hex(0x39424f),
            .selection = Color.hex(0xcfe0f7),
            .selection_inactive = Color.hex(0xe3eaf3),
            .cursor = Color.hex(0x1f2733),
            .find_hit = Color.hex(0xffe9a8),
            .find_hit_active = Color.hex(0xffc94d),
            .bracket_match = Color.hex(0xbcd6f0),
            .indent_guide = Color.hex(0xe2e7ee),
            .fold_marker = Color.hex(0x5c6673),
            .syn_keyword = Color.hex(0x9c27b0),
            .syn_type = Color.hex(0x1565c0),
            .syn_fn = Color.hex(0x2e7d32),
            .syn_var = Color.hex(0x1f2733),
            .syn_field = Color.hex(0x8a5a00),
            .syn_str = Color.hex(0x2e7d32),
            .syn_num = Color.hex(0xb35a00),
            .syn_comment = Color.hex(0x7a848f),
            .syn_doc = Color.hex(0x557a2f),
            .syn_punct = Color.hex(0x5c6673),
            .syn_builtin = Color.hex(0x0f7b8a),
            .syn_attr = Color.hex(0x8a5a00),
            .toast_bg = Color.hex(0xdfe6ef),
            .shadow = Color.hex(0x33404f).withAlpha(40),
            .scrollbar = Color.hex(0xc3ccd6),
            .scrollbar_hover = Color.hex(0xa8b2be),
        };
    }

    pub fn byName(name: []const u8) ?Theme {
        if (std.mem.eql(u8, name, "dark")) return dark();
        if (std.mem.eql(u8, name, "light")) return light();
        return null;
    }

    /// Color for a syntax slot, indexed by `lang.TokenKind` order:
    /// plain, keyword, type, fn, var, field, str, num, comment, doc, punct,
    /// builtin, attr, err, warn.
    pub fn synColor(self: Theme, kind: u8) Color {
        return switch (kind) {
            1 => self.syn_keyword,
            2 => self.syn_type,
            3 => self.syn_fn,
            4 => self.syn_var,
            5 => self.syn_field,
            6 => self.syn_str,
            7 => self.syn_num,
            8 => self.syn_comment,
            9 => self.syn_doc,
            10 => self.syn_punct,
            11 => self.syn_builtin,
            12 => self.syn_attr,
            13 => self.err,
            14 => self.warn,
            else => self.text,
        };
    }
};

test "themes are distinguishable" {
    const d = Theme.dark();
    const l = Theme.light();
    try std.testing.expect(!Color.eql(d.bg, l.bg));
    try std.testing.expect(Theme.byName("light") != null);
    try std.testing.expect(Theme.byName("nope") == null);
    try std.testing.expect(Color.eql(d.syn_keyword, d.synColor(1)));
}
