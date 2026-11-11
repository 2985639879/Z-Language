//! IDE command registry: every user-visible action, its menu label, the default
//! key binding and the command-palette category. `app.zig` dispatches on the
//! enum; the menu bar / palette / shortcut help all read their labels from here
//! so nothing drifts.
//!
//! OWNER: Lead.

const std = @import("std");
const platform = @import("platform.zig");

pub const Command = enum {
    // file
    new_file,
    open_file,
    open_folder,
    save,
    save_as,
    save_all,
    close_tab,
    close_all_tabs,
    reload_file,
    quit,
    // edit
    undo,
    redo,
    cut,
    copy,
    paste,
    select_all,
    duplicate_line,
    move_line_up,
    move_line_down,
    delete_line,
    toggle_comment,
    indent,
    outdent,
    format_document,
    format_all,
    toggle_fold,
    fold_all,
    unfold_all,
    // search / navigation
    find,
    replace,
    find_next,
    find_prev,
    find_in_files,
    goto_line,
    goto_definition,
    find_references,
    rename_symbol,
    document_symbols,
    quick_open,
    // view
    toggle_sidebar,
    toggle_panel,
    toggle_output,
    toggle_problems,
    toggle_terminal,
    toggle_theme,
    zoom_in,
    zoom_out,
    zoom_reset,
    next_tab,
    prev_tab,
    focus_editor,
    focus_explorer,
    // build / run
    build,
    run,
    run_tests,
    check,
    lint,
    stop_task,
    clear_output,
    // help
    palette,
    shortcut_help,
    about,
};

pub const Category = enum { file, edit, search, view, build, help };

pub const Meta = struct {
    cmd: Command,
    /// English label (menu + palette default).
    label: []const u8,
    /// Chinese label (shown in the tooltip/status hint and the about box).
    zh: []const u8,
    category: Category,
    /// Default binding description, e.g. "Ctrl+S" ("" = unbound).
    key: []const u8,
};

pub const table = [_]Meta{
    .{ .cmd = .new_file, .label = "New File", .zh = "新建文件", .category = .file, .key = "Ctrl+N" },
    .{ .cmd = .open_file, .label = "Open File…", .zh = "打开文件", .category = .file, .key = "Ctrl+O" },
    .{ .cmd = .open_folder, .label = "Open Folder…", .zh = "打开文件夹", .category = .file, .key = "Ctrl+K Ctrl+O" },
    .{ .cmd = .save, .label = "Save", .zh = "保存", .category = .file, .key = "Ctrl+S" },
    .{ .cmd = .save_as, .label = "Save As…", .zh = "另存为", .category = .file, .key = "Ctrl+Shift+S" },
    .{ .cmd = .save_all, .label = "Save All", .zh = "全部保存", .category = .file, .key = "Ctrl+Alt+S" },
    .{ .cmd = .close_tab, .label = "Close Tab", .zh = "关闭标签", .category = .file, .key = "Ctrl+W" },
    .{ .cmd = .close_all_tabs, .label = "Close All Tabs", .zh = "关闭全部标签", .category = .file, .key = "Ctrl+K Ctrl+W" },
    .{ .cmd = .reload_file, .label = "Reload From Disk", .zh = "从磁盘重载", .category = .file, .key = "" },
    .{ .cmd = .quit, .label = "Exit", .zh = "退出", .category = .file, .key = "Alt+F4" },

    .{ .cmd = .undo, .label = "Undo", .zh = "撤销", .category = .edit, .key = "Ctrl+Z" },
    .{ .cmd = .redo, .label = "Redo", .zh = "重做", .category = .edit, .key = "Ctrl+Y" },
    .{ .cmd = .cut, .label = "Cut", .zh = "剪切", .category = .edit, .key = "Ctrl+X" },
    .{ .cmd = .copy, .label = "Copy", .zh = "复制", .category = .edit, .key = "Ctrl+C" },
    .{ .cmd = .paste, .label = "Paste", .zh = "粘贴", .category = .edit, .key = "Ctrl+V" },
    .{ .cmd = .select_all, .label = "Select All", .zh = "全选", .category = .edit, .key = "Ctrl+A" },
    .{ .cmd = .duplicate_line, .label = "Duplicate Line", .zh = "复制当前行", .category = .edit, .key = "Shift+Alt+Down" },
    .{ .cmd = .move_line_up, .label = "Move Line Up", .zh = "上移行", .category = .edit, .key = "Alt+Up" },
    .{ .cmd = .move_line_down, .label = "Move Line Down", .zh = "下移行", .category = .edit, .key = "Alt+Down" },
    .{ .cmd = .delete_line, .label = "Delete Line", .zh = "删除当前行", .category = .edit, .key = "Ctrl+Shift+K" },
    .{ .cmd = .toggle_comment, .label = "Toggle Line Comment", .zh = "切换行注释", .category = .edit, .key = "Ctrl+/" },
    .{ .cmd = .indent, .label = "Indent", .zh = "增加缩进", .category = .edit, .key = "Tab" },
    .{ .cmd = .outdent, .label = "Outdent", .zh = "减少缩进", .category = .edit, .key = "Shift+Tab" },
    .{ .cmd = .format_document, .label = "Format Document", .zh = "格式化文档", .category = .edit, .key = "Shift+Alt+F" },
    .{ .cmd = .format_all, .label = "Format All Files", .zh = "格式化全部", .category = .edit, .key = "" },
    .{ .cmd = .toggle_fold, .label = "Toggle Fold", .zh = "折叠/展开", .category = .edit, .key = "Ctrl+Shift+[" },
    .{ .cmd = .fold_all, .label = "Fold All", .zh = "全部折叠", .category = .edit, .key = "Ctrl+K Ctrl+0" },
    .{ .cmd = .unfold_all, .label = "Unfold All", .zh = "全部展开", .category = .edit, .key = "Ctrl+K Ctrl+J" },

    .{ .cmd = .find, .label = "Find", .zh = "查找", .category = .search, .key = "Ctrl+F" },
    .{ .cmd = .replace, .label = "Replace", .zh = "替换", .category = .search, .key = "Ctrl+H" },
    .{ .cmd = .find_next, .label = "Find Next", .zh = "查找下一个", .category = .search, .key = "F3" },
    .{ .cmd = .find_prev, .label = "Find Previous", .zh = "查找上一个", .category = .search, .key = "Shift+F3" },
    .{ .cmd = .find_in_files, .label = "Search In Files", .zh = "全局搜索", .category = .search, .key = "Ctrl+Shift+F" },
    .{ .cmd = .goto_line, .label = "Go To Line", .zh = "跳转到行", .category = .search, .key = "Ctrl+G" },
    .{ .cmd = .goto_definition, .label = "Go To Definition", .zh = "跳转定义", .category = .search, .key = "F12" },
    .{ .cmd = .find_references, .label = "Find References", .zh = "查找引用", .category = .search, .key = "Shift+F12" },
    .{ .cmd = .rename_symbol, .label = "Rename Symbol", .zh = "重命名符号", .category = .search, .key = "F2" },
    .{ .cmd = .document_symbols, .label = "Document Symbols", .zh = "文档符号", .category = .search, .key = "Ctrl+Shift+O" },
    .{ .cmd = .quick_open, .label = "Quick Open File", .zh = "快速打开文件", .category = .search, .key = "Ctrl+P" },

    .{ .cmd = .toggle_sidebar, .label = "Toggle Sidebar", .zh = "切换侧栏", .category = .view, .key = "Ctrl+B" },
    .{ .cmd = .toggle_panel, .label = "Toggle Bottom Panel", .zh = "切换底部面板", .category = .view, .key = "Ctrl+J" },
    .{ .cmd = .toggle_output, .label = "Show Output", .zh = "显示输出", .category = .view, .key = "" },
    .{ .cmd = .toggle_problems, .label = "Show Problems", .zh = "显示问题", .category = .view, .key = "Ctrl+Shift+M" },
    .{ .cmd = .toggle_terminal, .label = "Toggle Terminal", .zh = "切换终端", .category = .view, .key = "Ctrl+`" },
    .{ .cmd = .toggle_theme, .label = "Toggle Theme", .zh = "切换主题", .category = .view, .key = "Ctrl+K T" },
    .{ .cmd = .zoom_in, .label = "Zoom In", .zh = "放大", .category = .view, .key = "Ctrl+=" },
    .{ .cmd = .zoom_out, .label = "Zoom Out", .zh = "缩小", .category = .view, .key = "Ctrl+-" },
    .{ .cmd = .zoom_reset, .label = "Reset Zoom", .zh = "重置缩放", .category = .view, .key = "Ctrl+0" },
    .{ .cmd = .next_tab, .label = "Next Tab", .zh = "下一个标签", .category = .view, .key = "Ctrl+Tab" },
    .{ .cmd = .prev_tab, .label = "Previous Tab", .zh = "上一个标签", .category = .view, .key = "Ctrl+Shift+Tab" },
    .{ .cmd = .focus_editor, .label = "Focus Editor", .zh = "聚焦编辑器", .category = .view, .key = "Ctrl+1" },
    .{ .cmd = .focus_explorer, .label = "Focus Explorer", .zh = "聚焦资源管理器", .category = .view, .key = "Ctrl+2" },

    .{ .cmd = .build, .label = "Build", .zh = "构建", .category = .build, .key = "Ctrl+Shift+B" },
    .{ .cmd = .run, .label = "Run", .zh = "运行", .category = .build, .key = "F5" },
    .{ .cmd = .run_tests, .label = "Run Tests", .zh = "运行测试", .category = .build, .key = "Ctrl+Shift+T" },
    .{ .cmd = .check, .label = "Check", .zh = "检查", .category = .build, .key = "Ctrl+Shift+C" },
    .{ .cmd = .lint, .label = "Lint", .zh = "静态检查", .category = .build, .key = "" },
    .{ .cmd = .stop_task, .label = "Stop Running Task", .zh = "停止任务", .category = .build, .key = "Ctrl+Shift+X" },
    .{ .cmd = .clear_output, .label = "Clear Output", .zh = "清空输出", .category = .build, .key = "" },

    .{ .cmd = .palette, .label = "Command Palette…", .zh = "命令面板", .category = .help, .key = "Ctrl+Shift+P" },
    .{ .cmd = .shortcut_help, .label = "Keyboard Shortcuts", .zh = "快捷键一览", .category = .help, .key = "F1" },
    .{ .cmd = .about, .label = "About Z IDE", .zh = "关于", .category = .help, .key = "" },
};

pub fn meta(cmd: Command) Meta {
    for (table) |m| {
        if (m.cmd == cmd) return m;
    }
    return .{ .cmd = cmd, .label = @tagName(cmd), .zh = "", .category = .help, .key = "" };
}

pub fn all() []const Meta {
    return &table;
}

// ---------------------------------------------------------------------------
// Key chords
// ---------------------------------------------------------------------------

/// A binding: either a named key or a printable ASCII character.
pub const KeyChord = struct {
    key: ?platform.Key = null,
    ch: u8 = 0,
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,

    pub fn matches(self: KeyChord, ev: platform.KeyEvent) bool {
        if (self.ctrl != ev.mods.ctrl or self.shift != ev.mods.shift or self.alt != ev.mods.alt) return false;
        if (self.key) |k| return k == ev.key;
        return false;
    }

    /// Match a printable character event (backend sends `Event.text` for those).
    pub fn matchesChar(self: KeyChord, ch: u8, mods: platform.Modifiers) bool {
        if (self.ch == 0 or ch != self.ch) return false;
        if (self.ctrl != mods.ctrl or self.shift != mods.shift or self.alt != mods.alt) return false;
        return true;
    }
};

pub const Binding = struct { chord: KeyChord, cmd: Command };

fn named(key: platform.Key, ctrl: bool, shift: bool, alt: bool, cmd: Command) Binding {
    return .{ .chord = .{ .key = key, .ctrl = ctrl, .shift = shift, .alt = alt }, .cmd = cmd };
}

fn chr(c: u8, ctrl: bool, shift: bool, alt: bool, cmd: Command) Binding {
    return .{ .chord = .{ .ch = c, .ctrl = ctrl, .shift = shift, .alt = alt }, .cmd = cmd };
}

/// Default key map. `app.zig` may override per-settings later; a user binding
/// simply wins by being searched first.
pub const bindings = [_]Binding{
    // Ctrl+<letter> — these arrive as `Event.text` on Win32 when Ctrl is held.
    chr('n', true, false, false, .new_file),
    chr('o', true, false, false, .open_file),
    chr('s', true, false, false, .save),
    chr('s', true, true, false, .save_as),
    chr('s', true, false, true, .save_all),
    chr('w', true, false, false, .close_tab),
    chr('z', true, false, false, .undo),
    chr('z', true, true, false, .redo),
    chr('y', true, false, false, .redo),
    chr('x', true, false, false, .cut),
    chr('c', true, false, false, .copy),
    chr('v', true, false, false, .paste),
    chr('a', true, false, false, .select_all),
    chr('/', true, false, false, .toggle_comment),
    chr('f', true, false, false, .find),
    chr('h', true, false, false, .replace),
    chr('f', true, true, false, .find_in_files),
    chr('g', true, false, false, .goto_line),
    chr('p', true, false, false, .quick_open),
    chr('p', true, true, false, .palette),
    chr('b', true, false, false, .toggle_sidebar),
    chr('j', true, false, false, .toggle_panel),
    chr('m', true, true, false, .toggle_problems),
    chr('`', true, false, false, .toggle_terminal),
    chr('k', true, true, false, .delete_line),
    chr('[', true, true, false, .toggle_fold),
    chr('o', true, true, false, .document_symbols),
    chr('=', true, false, false, .zoom_in),
    chr('-', true, false, false, .zoom_out),
    chr('0', true, false, false, .zoom_reset),
    chr('b', true, true, false, .build),
    chr('t', true, true, false, .run_tests),
    chr('c', true, true, false, .check),
    chr('x', true, true, false, .stop_task),
    chr('1', true, false, false, .focus_editor),
    chr('2', true, false, false, .focus_explorer),
    chr('f', true, false, true, .format_document),
    chr('f', true, true, true, .format_all),
    chr('\t', true, false, false, .next_tab),
    chr('\t', true, true, false, .prev_tab),

    named(.f1, false, false, false, .shortcut_help),
    named(.f2, false, false, false, .rename_symbol),
    named(.f3, false, false, false, .find_next),
    named(.f3, false, true, false, .find_prev),
    named(.f5, false, false, false, .run),
    named(.f12, false, false, false, .goto_definition),
    named(.f12, false, true, false, .find_references),
    named(.up, false, false, true, .move_line_up),
    named(.down, false, false, true, .move_line_down),
    named(.down, false, true, true, .duplicate_line),
    named(.tab, false, false, false, .indent),
};

/// Resolve a named-key event to a command.
pub fn forKey(ev: platform.KeyEvent) ?Command {
    for (bindings) |b| {
        if (b.chord.key == null) continue;
        if (b.chord.matches(ev)) return b.cmd;
    }
    return null;
}

/// Resolve a printable-character event to a command (Ctrl+letter combos).
pub fn forChar(ch: u8, mods: platform.Modifiers) ?Command {
    for (bindings) |b| {
        if (b.chord.ch == 0) continue;
        if (b.chord.matchesChar(ch, mods)) return b.cmd;
    }
    return null;
}

/// Case-insensitive subsequence match used by the command palette.
pub fn fuzzyMatch(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    var i: usize = 0;
    for (haystack) |c| {
        if (i >= needle.len) break;
        if (std.ascii.toLower(c) == std.ascii.toLower(needle[i])) i += 1;
    }
    return i == needle.len;
}

test "every command has metadata and a unique label" {
    for (table) |m| {
        try std.testing.expect(m.label.len > 0);
        try std.testing.expectEqual(m.cmd, meta(m.cmd).cmd);
    }
    var seen = std.StringHashMap(void).init(std.testing.allocator);
    defer seen.deinit();
    for (table) |m| {
        if (seen.contains(m.label)) return error.DuplicateLabel;
        try seen.put(m.label, {});
    }
}

test "default bindings resolve" {
    try std.testing.expectEqual(Command.save, forChar('s', .{ .ctrl = true }).?);
    try std.testing.expectEqual(Command.palette, forChar('p', .{ .ctrl = true, .shift = true }).?);
    try std.testing.expect(forChar('s', .{}) == null);
    try std.testing.expectEqual(Command.goto_definition, forKey(.{ .key = .f12 }).?);
    try std.testing.expectEqual(Command.rename_symbol, forKey(.{ .key = .f2 }).?);
    try std.testing.expect(forKey(.{ .key = .f7 }) == null);
}

test "fuzzy match" {
    try std.testing.expect(fuzzyMatch("Format Document", "fdoc"));
    try std.testing.expect(fuzzyMatch("Format Document", ""));
    try std.testing.expect(!fuzzyMatch("Format Document", "zzz"));
    try std.testing.expect(fuzzyMatch("SAVE", "save"));
}
