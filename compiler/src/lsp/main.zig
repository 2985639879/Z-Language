//! `z lsp` — Language Server Protocol server over stdio (JSON-RPC 2.0, LSP 3.17 subset).
//!
//! Reuses the shared analyzer (`compiler/src/langsrv/lang.zig`, also used by `zide`) so editor features stay in sync with
//! `z fmt`/`z check` semantics. Transport is the standard `Content-Length`-framed stdio
//! channel; no sockets, no threads.
//!
//! Supported requests/notifications:
//!   initialize / initialized / shutdown / exit
//!   textDocument/didOpen, textDocument/didChange (full sync), textDocument/didClose
//!   textDocument/completion, textDocument/hover, textDocument/definition
//!   textDocument/formatting
//! and the server pushes `textDocument/publishDiagnostics` after every open/change.
//!
//! OWNER: Lead.

const std = @import("std");
const lang = @import("../langsrv/lang.zig");

pub const help_text =
    \\z lsp — Language Server Protocol server (stdio)
    \\
    \\USAGE:
    \\    z lsp [--root <dir>]
    \\
    \\Speaks JSON-RPC 2.0 with `Content-Length` framing on stdin/stdout. Point an editor's
    \\LSP client at `z lsp`; the project root defaults to the working directory.
    \\
;

/// One open document (full-sync: the client sends the whole text on change).
const Doc = struct {
    text: []u8,
};

pub fn main(alloc: std.mem.Allocator, args: []const []const u8) !u8 {
    var root: []const u8 = ".";
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            try std.io.getStdOut().writeAll(help_text);
            return 0;
        } else if (std.mem.eql(u8, a, "--root")) {
            i += 1;
            if (i < args.len) root = args[i];
        }
    }

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    var analyzer = lang.Analyzer.init(alloc, root);
    defer analyzer.deinit();

    var docs = std.StringHashMap(Doc).init(alloc);
    defer {
        var it = docs.iterator();
        while (it.next()) |e| {
            alloc.free(e.key_ptr.*);
            alloc.free(e.value_ptr.text);
        }
        docs.deinit();
    }

    const stdin = std.io.getStdIn();
    const stdout = std.io.getStdOut();
    var in_buf = std.io.bufferedReader(stdin.reader());
    const reader = in_buf.reader();

    var running = true;
    while (running) {
        const frame = readFrame(alloc, reader) catch |e| switch (e) {
            error.EndOfStream => break,
            else => {
                std.debug.print("z lsp: read error {s}\n", .{@errorName(e)});
                return 1;
            },
        };
        defer alloc.free(frame);
        if (frame.len == 0) continue;

        var parsed = std.json.parseFromSlice(std.json.Value, alloc, frame, .{}) catch {
            // Malformed JSON: answer with a parse error (id 0) and keep going.
            try writeError(alloc, stdout, null, -32700, "parse error");
            continue;
        };
        defer parsed.deinit();
        const root_obj = switch (parsed.value) {
            .object => |o| o,
            else => continue,
        };
        const method_v = root_obj.get("method") orelse continue;
        const method = switch (method_v) {
            .string => |s| s,
            else => continue,
        };
        const id_v: ?std.json.Value = root_obj.get("id");
        const params: ?std.json.Value = root_obj.get("params");

        // ---- lifecycle ---------------------------------------------------
        if (std.mem.eql(u8, method, "initialize")) {
            try writeResult(alloc, stdout, id_v, initializeResult());
            continue;
        }
        if (std.mem.eql(u8, method, "initialized")) continue;
        if (std.mem.eql(u8, method, "shutdown")) {
            try writeResult(alloc, stdout, id_v, "null");
            continue;
        }
        if (std.mem.eql(u8, method, "exit")) {
            running = false;
            continue;
        }

        // ---- documents ---------------------------------------------------
        if (std.mem.eql(u8, method, "textDocument/didOpen")) {
            if (params) |p| {
                if (textDocUri(p)) |uri| {
                    if (textDocText(p)) |text| {
                        try storeDoc(alloc, &docs, uri, text);
                        try publishDiagnostics(alloc, &analyzer, stdout, uri, text);
                    }
                }
            }
            continue;
        }
        if (std.mem.eql(u8, method, "textDocument/didChange")) {
            if (params) |p| {
                if (textDocUri(p)) |uri| {
                    if (changedText(p)) |text| {
                        try storeDoc(alloc, &docs, uri, text);
                        try publishDiagnostics(alloc, &analyzer, stdout, uri, text);
                    }
                }
            }
            continue;
        }
        if (std.mem.eql(u8, method, "textDocument/didClose")) continue;

        // ---- features ----------------------------------------------------
        if (std.mem.eql(u8, method, "textDocument/completion")) {
            if (params) |p| {
                const uri = textDocUri(p) orelse "";
                const text = textDocText(p) orelse (docs.get(uri) orelse Doc{ .text = @constCast("") }).text;
                const pos = positionOf(p);
                var a = std.heap.ArenaAllocator.init(alloc);
                defer a.deinit();
                const items = analyzer.complete(a.allocator(), uri, text, pos.line, pos.character) catch &[_]lang.Completion{};
                try writeCompletion(alloc, stdout, id_v, items);
            } else try writeResult(alloc, stdout, id_v, "[]");
            continue;
        }
        if (std.mem.eql(u8, method, "textDocument/hover")) {
            if (params) |p| {
                const uri = textDocUri(p) orelse "";
                const text = textDocText(p) orelse (docs.get(uri) orelse Doc{ .text = @constCast("") }).text;
                const pos = positionOf(p);
                var a = std.heap.ArenaAllocator.init(alloc);
                defer a.deinit();
                const info = analyzer.hover(a.allocator(), uri, text, pos.line, pos.character) catch null;
                if (info) |h| {
                    try writeHover(alloc, stdout, id_v, h.markdown);
                } else try writeResult(alloc, stdout, id_v, "null");
            } else try writeResult(alloc, stdout, id_v, "null");
            continue;
        }
        if (std.mem.eql(u8, method, "textDocument/definition")) {
            if (params) |p| {
                const uri = textDocUri(p) orelse "";
                const text = textDocText(p) orelse (docs.get(uri) orelse Doc{ .text = @constCast("") }).text;
                const pos = positionOf(p);
                var a = std.heap.ArenaAllocator.init(alloc);
                defer a.deinit();
                const loc = analyzer.definition(a.allocator(), uri, text, pos.line, pos.character) catch null;
                if (loc) |l| {
                    try writeLocation(alloc, stdout, id_v, l.path, l.line, l.col);
                } else try writeResult(alloc, stdout, id_v, "null");
            } else try writeResult(alloc, stdout, id_v, "null");
            continue;
        }
        if (std.mem.eql(u8, method, "textDocument/formatting")) {
            if (params) |p| {
                const uri = textDocUri(p) orelse "";
                const text = textDocText(p) orelse (docs.get(uri) orelse Doc{ .text = @constCast("") }).text;
                var a = std.heap.ArenaAllocator.init(alloc);
                defer a.deinit();
                const formatted = analyzer.format(a.allocator(), uri, text) catch null;
                if (formatted) |f| {
                    try writeFullReplace(alloc, stdout, id_v, f, text);
                } else try writeResult(alloc, stdout, id_v, "null");
            } else try writeResult(alloc, stdout, id_v, "null");
            continue;
        }

        // Unknown method: respond only when the client expects a result.
        if (id_v != null) {
            try writeError(alloc, stdout, id_v, -32601, "method not found");
        }
    }
    return 0;
}

// ---------------------------------------------------------------------------
// JSON-RPC transport
// ---------------------------------------------------------------------------

fn readFrame(alloc: std.mem.Allocator, reader: anytype) ![]u8 {
    var content_length: usize = 0;
    var header_bytes: usize = 0;
    while (true) {
        const line = try reader.readUntilDelimiterAlloc(alloc, '\n', 8192);
        defer alloc.free(line);
        header_bytes += line.len + 1;
        const trimmed = std.mem.trimRight(u8, line, "\r");
        if (trimmed.len == 0) break;
        if (std.ascii.startsWithIgnoreCase(trimmed, "content-length:")) {
            const v = std.mem.trim(u8, trimmed["content-length:".len..], " \t");
            content_length = std.fmt.parseInt(usize, v, 10) catch 0;
        }
        if (header_bytes > 65536) return error.EndOfStream;
    }
    if (content_length == 0) return try alloc.dupe(u8, "");
    const buf = try alloc.alloc(u8, content_length);
    var got: usize = 0;
    while (got < content_length) {
        const n = try reader.read(buf[got..]);
        if (n == 0) return error.EndOfStream;
        got += n;
    }
    return buf;
}

fn writeFrame(alloc: std.mem.Allocator, stdout: anytype, body: []const u8) !void {
    const head = try std.fmt.allocPrint(alloc, "Content-Length: {d}\r\n\r\n", .{body.len});
    defer alloc.free(head);
    try stdout.writeAll(head);
    try stdout.writeAll(body);
}

fn idText(alloc: std.mem.Allocator, id: ?std.json.Value) ![]const u8 {
    const v = id orelse return try alloc.dupe(u8, "null");
    return switch (v) {
        .integer => |i| try std.fmt.allocPrint(alloc, "{d}", .{i}),
        .float => |f| try std.fmt.allocPrint(alloc, "{d}", .{f}),
        .string => |s| try std.fmt.allocPrint(alloc, "\"{s}\"", .{s}),
        else => try alloc.dupe(u8, "null"),
    };
}

fn writeResult(alloc: std.mem.Allocator, stdout: anytype, id: ?std.json.Value, result_json: []const u8) !void {
    const id_s = try idText(alloc, id);
    defer alloc.free(id_s);
    const body = try std.fmt.allocPrint(alloc, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{s}}}", .{ id_s, result_json });
    defer alloc.free(body);
    try writeFrame(alloc, stdout, body);
}

fn writeError(alloc: std.mem.Allocator, stdout: anytype, id: ?std.json.Value, code: i32, msg: []const u8) !void {
    const id_s = try idText(alloc, id);
    defer alloc.free(id_s);
    const body = try std.fmt.allocPrint(alloc, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":{d},\"message\":\"{s}\"}}}}", .{ id_s, code, msg });
    defer alloc.free(body);
    try writeFrame(alloc, stdout, body);
}

fn writeNotification(alloc: std.mem.Allocator, stdout: anytype, method: []const u8, params_json: []const u8) !void {
    const body = try std.fmt.allocPrint(alloc, "{{\"jsonrpc\":\"2.0\",\"method\":\"{s}\",\"params\":{s}}}", .{ method, params_json });
    defer alloc.free(body);
    try writeFrame(alloc, stdout, body);
}

fn initializeResult() []const u8 {
    return 
    \\{"capabilities":{
    \\"textDocumentSync":1,
    \\"completionProvider":{"triggerCharacters":["@",".",":"]},
    \\"hoverProvider":true,
    \\"definitionProvider":true,
    \\"documentFormattingProvider":true},
    \\"serverInfo":{"name":"z-lsp","version":"0.1"}}
    ;
}

// ---------------------------------------------------------------------------
// params helpers
// ---------------------------------------------------------------------------

fn textDocUri(params: std.json.Value) ?[]const u8 {
    const o = switch (params) {
        .object => |o| o,
        else => return null,
    };
    const td = o.get("textDocument") orelse return null;
    const tdo = switch (td) {
        .object => |x| x,
        else => return null,
    };
    const uri = tdo.get("uri") orelse return null;
    return switch (uri) {
        .string => |s| s,
        else => null,
    };
}

fn textDocText(params: std.json.Value) ?[]const u8 {
    const o = switch (params) {
        .object => |o| o,
        else => return null,
    };
    const td = o.get("textDocument") orelse return null;
    const tdo = switch (td) {
        .object => |x| x,
        else => return null,
    };
    const text = tdo.get("text") orelse return null;
    return switch (text) {
        .string => |s| s,
        else => null,
    };
}

const Pos = struct { line: u32 = 0, character: u32 = 0 };

fn positionOf(params: std.json.Value) Pos {
    const o = switch (params) {
        .object => |o| o,
        else => return Pos{},
    };
    const pv = o.get("position") orelse return Pos{};
    const po = switch (pv) {
        .object => |x| x,
        else => return Pos{},
    };
    var out = Pos{};
    if (po.get("line")) |l| out.line = switch (l) {
        .integer => |i| @intCast(@max(i, 0)),
        else => 0,
    };
    if (po.get("character")) |c| out.character = switch (c) {
        .integer => |i| @intCast(@max(i, 0)),
        else => 0,
    };
    return out;
}

/// Last `text` in `contentChanges` (full-sync clients send exactly one).
fn changedText(params: std.json.Value) ?[]const u8 {
    const o = switch (params) {
        .object => |o| o,
        else => return null,
    };
    const cc = o.get("contentChanges") orelse return null;
    const arr = switch (cc) {
        .array => |a| a,
        else => return null,
    };
    if (arr.items.len == 0) return null;
    const last = arr.items[arr.items.len - 1];
    const lo = switch (last) {
        .object => |x| x,
        else => return null,
    };
    const text = lo.get("text") orelse return null;
    return switch (text) {
        .string => |s| s,
        else => null,
    };
}

fn storeDoc(alloc: std.mem.Allocator, docs: *std.StringHashMap(Doc), uri: []const u8, text: []const u8) !void {
    if (docs.getPtr(uri)) |d| {
        alloc.free(d.text);
        d.text = try alloc.dupe(u8, text);
        return;
    }
    const key = try alloc.dupe(u8, uri);
    errdefer alloc.free(key);
    try docs.put(key, Doc{ .text = try alloc.dupe(u8, text) });
}

// ---------------------------------------------------------------------------
// feature responses
// ---------------------------------------------------------------------------

fn publishDiagnostics(alloc: std.mem.Allocator, analyzer: *lang.Analyzer, stdout: anytype, uri: []const u8, text: []const u8) !void {
    var a = std.heap.ArenaAllocator.init(alloc);
    defer a.deinit();
    const an = analyzer.analyze(a.allocator(), uri, text) catch {
        try writeNotification(alloc, stdout, "textDocument/publishDiagnostics", "{\"uri\":\"\",\"diagnostics\":[]}");
        return;
    };
    var list = std.ArrayList(u8).init(alloc);
    defer list.deinit();
    try list.appendSlice("{\"uri\":");
    try appendJsonString(&list, uri);
    try list.appendSlice(",\"diagnostics\":[");
    for (an.diags, 0..) |d, idx| {
        if (idx > 0) try list.append(',');
        const sev: u8 = switch (d.severity) {
            .err => 1,
            .warning => 2,
            else => 3,
        };
        try list.writer().print("{{\"range\":{{\"start\":{{\"line\":{d},\"character\":{d}}},\"end\":{{\"line\":{d},\"character\":{d}}}}},\"severity\":{d},\"code\":", .{ d.line, d.col, d.line, d.col + @max(d.len, 1), sev });
        try appendJsonString(&list, d.code);
        try list.appendSlice(",\"source\":\"z\",\"message\":");
        try appendJsonString(&list, d.message);
        try list.append('}');
    }
    try list.appendSlice("]}");
    try writeNotification(alloc, stdout, "textDocument/publishDiagnostics", list.items);
}

fn writeCompletion(alloc: std.mem.Allocator, stdout: anytype, id: ?std.json.Value, items: []const lang.Completion) !void {
    var list = std.ArrayList(u8).init(alloc);
    defer list.deinit();
    try list.append('[');
    for (items, 0..) |c, idx| {
        if (idx > 0) try list.append(',');
        const kind: u8 = switch (c.kind) {
            .fn_ => 3, // Function
            .method => 2, // Method
            .module, .import_ => 9, // Module
            .struct_, .class_ => 22, // Struct
            .enum_ => 13, // Enum
            .interface_ => 11, // Interface
            .const_ => 21, // Constant
            .field => 5, // Field
            .local => 6, // Variable
            .param => 6,
            .error_set => 30, // TypeParameter-ish
            else => 1, // Text
        };
        try list.writer().print("{{\"label\":", .{});
        try appendJsonString(&list, c.label);
        try list.writer().print(",\"kind\":{d},\"detail\":", .{kind});
        try appendJsonString(&list, c.detail);
        if (c.insert.len > 0) {
            try list.appendSlice(",\"insertText\":");
            try appendJsonString(&list, c.insert);
        }
        try list.append('}');
    }
    try list.append(']');
    try writeResult(alloc, stdout, id, list.items);
}

fn writeHover(alloc: std.mem.Allocator, stdout: anytype, id: ?std.json.Value, markdown: []const u8) !void {
    var list = std.ArrayList(u8).init(alloc);
    defer list.deinit();
    try list.appendSlice("{\"contents\":{\"kind\":\"markdown\",\"value\":");
    try appendJsonString(&list, markdown);
    try list.appendSlice("}}");
    try writeResult(alloc, stdout, id, list.items);
}

fn writeLocation(alloc: std.mem.Allocator, stdout: anytype, id: ?std.json.Value, path: []const u8, line: u32, col: u32) !void {
    var list = std.ArrayList(u8).init(alloc);
    defer list.deinit();
    try list.appendSlice("{\"uri\":");
    try appendJsonString(&list, path);
    try list.writer().print(",\"range\":{{\"start\":{{\"line\":{d},\"character\":{d}}},\"end\":{{\"line\":{d},\"character\":{d}}}}}}}", .{ line, col, line, col + 1 });
    try writeResult(alloc, stdout, id, list.items);
}

/// Formatting result: one edit replacing the whole document with `formatted`.
fn writeFullReplace(alloc: std.mem.Allocator, stdout: anytype, id: ?std.json.Value, formatted: []const u8, original: []const u8) !void {
    if (std.mem.eql(u8, formatted, original)) {
        try writeResult(alloc, stdout, id, "[]");
        return;
    }
    var lines: u32 = 0;
    var last_line_len: u32 = 0;
    for (original) |ch| {
        if (ch == '\n') {
            lines += 1;
            last_line_len = 0;
        } else last_line_len += 1;
    }
    var list = std.ArrayList(u8).init(alloc);
    defer list.deinit();
    try list.appendSlice("[{\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":");
    try list.writer().print("{d},\"character\":{d}}},\"newText\":", .{ lines, last_line_len });
    try appendJsonString(&list, formatted);
    try list.appendSlice("}]");
    try writeResult(alloc, stdout, id, list.items);
}

fn appendJsonString(list: *std.ArrayList(u8), s: []const u8) !void {
    try list.append('"');
    for (s) |ch| {
        switch (ch) {
            '"' => try list.appendSlice("\\\""),
            '\\' => try list.appendSlice("\\\\"),
            '\n' => try list.appendSlice("\\n"),
            '\r' => try list.appendSlice("\\r"),
            '\t' => try list.appendSlice("\\t"),
            else => {
                if (ch < 0x20) {
                    try list.writer().print("\\u{x:0>4}", .{ch});
                } else try list.append(ch);
            },
        }
    }
    try list.append('"');
}
