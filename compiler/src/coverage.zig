//! `z coverage` — coverage data reporting (lcov + function summary), M3-4.
//!
//! The compiler/runtime instrumentation (backend, `z build --coverage` /
//! `z test --coverage`) emits plain tab-separated coverage data files:
//!
//!     c_name<TAB>count<TAB>file<TAB>line
//!
//! where `c_name` is the instrumented counter/function name, `count` is the
//! execution count (decimal u64), `file` is the source file and `line` is the
//! 1-based source line. This module parses those files, aggregates counters,
//! writes a standard lcov tracefile and prints a per-file function summary.
//!
//! Public API (wired into `main.zig` by the Lead):
//!   pub fn report(alloc, args, stdout, stderr) !u8
//!       z coverage report [--out FILE] [--summary] [PATH...]
//!       PATH may be a data file or a directory (default pattern z-cov*.txt).
//!       No files / no valid records => exit 2; IO/usage errors => exit 1/2.
//!   pub fn run(alloc, args, stdout, stderr) !u8
//!       z coverage <report|clean> ...
//!   pub fn cleanDir(alloc, dir) !usize        deletes z-cov*.txt in `dir`
//!   pub fn parseDataFiles(alloc, paths) !ParseResult
//!   pub fn buildCoverage(alloc, records) ![]FileCoverage
//!   pub fn buildLcov(alloc, files) ![]u8
//!   pub fn buildSummary(alloc, files) ![]u8
//!   pub fn collectDefaultFiles(alloc, dir) ![][]const u8
//!
//! lcov record per source file:
//!   TN:                        (one empty test name at the top)
//!   SF:<file>
//!   FN:<line>,<name>           (one per distinct counter/function)
//!   FNDA:<hits>,<name>         (sum of counts for that counter)
//!   FNF:<n> FNH:<n>            (functions found / hit)
//!   DA:<line>,<count>          (sum of counts per line)
//!   LF:<n> LH:<n>              (lines found / hit)
//!   end_of_record
//!
//! Limitations (M3-4): function-level aggregation only (no branch coverage),
//! no LCOV merging/dedup beyond summing identical counters, no HTML/annotated
//! source export, and malformed data lines are skipped with a warning.
//!
//! Owner: tooling. `main.zig` wiring is done by the Lead.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Record = struct {
    /// Instrumented counter/function name.
    name: []const u8,
    /// Execution count (decimal u64 in the data file).
    count: u64,
    /// Source file exactly as written by instrumentation (trimmed).
    file: []const u8,
    /// 1-based source line.
    line: u32,
};

pub const BranchRecord = struct {
    file: []const u8,
    line: u32,
    count: u64,
};

pub const BranchCoverage = struct {
    line: u32,
    /// Number of times the condition evaluated true.
    true_count: u64,
    /// Number of times the condition was evaluated at all.
    total_count: u64,
};

pub const ParseStats = struct {
    records: usize = 0,
    invalid_lines: usize = 0,
    files: usize = 0,
};

pub const ParseResult = struct {
    records: []Record,
    /// M3-6 line-level counters (`@L<TAB>file<TAB>line<TAB>count`); when present
    /// they take precedence over function-declaration lines for `DA:` records.
    line_records: []Record = &.{},
    /// M3-7 branch counters: `@B` (condition true count) and `@N` (condition total
    /// evaluations) keyed by (file,line); BRDA/BRF/BRH are derived from these.
    branch_true: []BranchRecord = &.{},
    branch_total: []BranchRecord = &.{},
    stats: ParseStats,
};

pub const FunctionCoverage = struct {
    name: []const u8,
    /// First (lowest) line recorded for this counter/function.
    line: u32,
    /// Sum of all counts recorded for this function.
    hits: u64,
};

pub const LineCoverage = struct {
    line: u32,
    hits: u64,
};

pub const FileCoverage = struct {
    file: []const u8,
    functions: []FunctionCoverage,
    lines: []LineCoverage,
    branches: []BranchCoverage = &.{},
    fn_found: usize,
    fn_hit: usize,
    line_found: usize,
    line_hit: usize,
    br_found: usize = 0,
    br_hit: usize = 0,
};

pub const default_pattern_prefix = "z-cov";
pub const default_pattern_suffix = ".txt";
pub const default_out = "coverage.info";

/// Optional coverage gates for `z coverage report` (§19.1 M3-16). Percentages
/// are 0..100 inclusive; `null` means the metric is not gated.
pub const Thresholds = struct {
    min_lines: ?f64 = null,
    min_functions: ?f64 = null,
};

/// Parse a 0..100 percentage for --min-lines/--min-functions.
pub fn parsePercent(text: []const u8) !f64 {
    const v = std.fmt.parseFloat(f64, text) catch return error.InvalidPercent;
    if (!std.math.isFinite(v) or v < 0.0 or v > 100.0) return error.InvalidPercent;
    return v;
}

// ===========================================================================
// CLI entry points
// ===========================================================================

pub fn run(alloc: Allocator, args: []const []const u8, stdout: anytype, stderr: anytype) !u8 {
    if (args.len == 0) {
        try usage(stdout);
        return 2;
    }
    const sub = args[0];
    const rest = args[1..];
    if (std.mem.eql(u8, sub, "report")) return report(alloc, rest, stdout, stderr);
    if (std.mem.eql(u8, sub, "clean")) {
        if (rest.len != 0) {
            try stderr.writeAll("z coverage clean: takes no arguments (removes z-cov*.txt in the current directory)\n");
            return 2;
        }
        const removed = try cleanDir(alloc, ".");
        try stdout.print("coverage: removed {d} coverage data file(s)\n", .{removed});
        return 0;
    }
    try stderr.print("z coverage: unknown subcommand '{s}' (expected report | clean)\n", .{sub});
    return 2;
}

fn usage(w: anytype) !void {
    try w.writeAll(
        \\usage: z coverage <report|clean> [options]
        \\
        \\  z coverage report [--out FILE] [--summary]
        \\                      [--min-lines PCT] [--min-functions PCT] [PATH...]
        \\      Read coverage data (z-cov*.txt by default; a PATH may be a
        \\      data file or a directory), write lcov to FILE (default: coverage.info),
        \\      optionally print a function-coverage summary, and enforce minimum
        \\      line/function coverage percentages (exit 1 when below).
        \\
        \\  z coverage clean
        \\      Remove z-cov*.txt coverage data files in the current directory.
        \\
    );
}

pub fn report(alloc: Allocator, args: []const []const u8, stdout: anytype, stderr: anytype) !u8 {
    var out_path: []const u8 = default_out;
    var want_summary = false;
    var thresholds = Thresholds{};
    var paths = std.ArrayList([]const u8).init(alloc);
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--out")) {
            i += 1;
            if (i >= args.len) {
                try stderr.writeAll("z coverage report: missing value for --out\n");
                return 2;
            }
            out_path = args[i];
        } else if (std.mem.startsWith(u8, arg, "--out=")) {
            out_path = arg["--out=".len..];
        } else if (std.mem.eql(u8, arg, "--summary")) {
            want_summary = true;
        } else if (std.mem.eql(u8, arg, "--min-lines")) {
            i += 1;
            if (i >= args.len) {
                try stderr.writeAll("z coverage report: missing value for --min-lines\n");
                return 2;
            }
            thresholds.min_lines = parsePercent(args[i]) catch {
                try stderr.print("z coverage report: invalid --min-lines '{s}' (expected 0..100)\n", .{args[i]});
                return 2;
            };
        } else if (std.mem.startsWith(u8, arg, "--min-lines=")) {
            const v = arg["--min-lines=".len..];
            thresholds.min_lines = parsePercent(v) catch {
                try stderr.print("z coverage report: invalid --min-lines '{s}' (expected 0..100)\n", .{v});
                return 2;
            };
        } else if (std.mem.eql(u8, arg, "--min-functions")) {
            i += 1;
            if (i >= args.len) {
                try stderr.writeAll("z coverage report: missing value for --min-functions\n");
                return 2;
            }
            thresholds.min_functions = parsePercent(args[i]) catch {
                try stderr.print("z coverage report: invalid --min-functions '{s}' (expected 0..100)\n", .{args[i]});
                return 2;
            };
        } else if (std.mem.startsWith(u8, arg, "--min-functions=")) {
            const v = arg["--min-functions=".len..];
            thresholds.min_functions = parsePercent(v) catch {
                try stderr.print("z coverage report: invalid --min-functions '{s}' (expected 0..100)\n", .{v});
                return 2;
            };
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try usage(stdout);
            return 0;
        } else if (arg.len > 0 and arg[0] == '-') {
            try stderr.print("z coverage report: unknown option '{s}'\n", .{arg});
            return 2;
        } else {
            try paths.append(arg);
        }
    }

    // Resolve data files: explicit paths (files or directories), otherwise the
    // default `z-cov*.txt` pattern in the current directory.
    var files = std.ArrayList([]const u8).init(alloc);
    if (paths.items.len == 0) {
        const found = try collectDefaultFiles(alloc, ".");
        try files.appendSlice(found);
    } else {
        for (paths.items) |p| {
            const stat = std.fs.cwd().statFile(p) catch {
                try stderr.print("z coverage report: cannot stat '{s}'\n", .{p});
                return 1;
            };
            if (stat.kind == .directory) {
                const found = try collectDefaultFiles(alloc, p);
                try files.appendSlice(found);
            } else {
                try files.append(p);
            }
        }
    }
    sortStrings(files.items);
    if (files.items.len == 0) {
        try stderr.print("z coverage report: no coverage data files found ({s}*{s})\n", .{ default_pattern_prefix, default_pattern_suffix });
        return 2;
    }

    const parsed = try parseDataFiles(alloc, files.items);
    if (parsed.stats.invalid_lines != 0) {
        try stderr.print("z coverage report: skipped {d} malformed line(s)\n", .{parsed.stats.invalid_lines});
    }
    if (parsed.records.len == 0) {
        try stderr.writeAll("z coverage report: no valid coverage records\n");
        return 2;
    }
    const coverage = try buildCoverage(alloc, parsed.records, parsed.line_records, parsed.branch_true, parsed.branch_total);
    const lcov = try buildLcov(alloc, coverage);
    const file = std.fs.cwd().createFile(out_path, .{ .truncate = true }) catch |e| {
        try stderr.print("z coverage report: cannot write '{s}': {s}\n", .{ out_path, @errorName(e) });
        return 1;
    };
    defer file.close();
    file.writeAll(lcov) catch |e| {
        try stderr.print("z coverage report: cannot write '{s}': {s}\n", .{ out_path, @errorName(e) });
        return 1;
    };
    try stdout.print("coverage: wrote {s} ({d} file(s), {d} record(s))\n", .{ out_path, coverage.len, parsed.records.len });
    if (want_summary) try stdout.writeAll(try buildSummary(alloc, coverage));

    // M3-16 coverage threshold gate: aggregate function/line coverage across
    // all files and compare with the requested minimum percentages. The lcov
    // output is still written before failing, so CI can upload it.
    var total_fn_found: usize = 0;
    var total_fn_hit: usize = 0;
    var total_line_found: usize = 0;
    var total_line_hit: usize = 0;
    for (coverage) |fc| {
        total_fn_found += fc.fn_found;
        total_fn_hit += fc.fn_hit;
        total_line_found += fc.line_found;
        total_line_hit += fc.line_hit;
    }
    var gate_failed = false;
    if (thresholds.min_functions) |min| {
        const pct = percentOf(total_fn_hit, total_fn_found);
        const pass = pct >= min;
        gate_failed = gate_failed or !pass;
        try stdout.print("coverage gate: functions {d:.1}% ({d}/{d}) min {d:.1}% {s}\n", .{
            pct, total_fn_hit, total_fn_found, min, if (pass) "PASS" else "FAIL (below threshold)",
        });
    }
    if (thresholds.min_lines) |min| {
        const pct = percentOf(total_line_hit, total_line_found);
        const pass = pct >= min;
        gate_failed = gate_failed or !pass;
        try stdout.print("coverage gate: lines {d:.1}% ({d}/{d}) min {d:.1}% {s}\n", .{
            pct, total_line_hit, total_line_found, min, if (pass) "PASS" else "FAIL (below threshold)",
        });
    }
    if (gate_failed) {
        try stderr.writeAll("z coverage report: coverage below threshold\n");
        return 1;
    }
    return 0;
}

fn percentOf(hit: usize, found: usize) f64 {
    if (found == 0) return 0.0;
    return 100.0 * @as(f64, @floatFromInt(hit)) / @as(f64, @floatFromInt(found));
}

/// Delete `z-cov*.txt` files directly inside `dir`; returns the number removed.
pub fn cleanDir(alloc: Allocator, dir: []const u8) !usize {
    const files = try collectDefaultFiles(alloc, dir);
    var removed: usize = 0;
    for (files) |path| {
        std.fs.cwd().deleteFile(path) catch continue;
        removed += 1;
    }
    return removed;
}

// ===========================================================================
// Data parsing
// ===========================================================================

pub fn parseDataFiles(alloc: Allocator, paths: []const []const u8) !ParseResult {
    var records = std.ArrayList(Record).init(alloc);
    var line_records = std.ArrayList(Record).init(alloc);
    var branch_true = std.ArrayList(BranchRecord).init(alloc);
    var branch_total = std.ArrayList(BranchRecord).init(alloc);
    var stats = ParseStats{};
    for (paths) |path| {
        parseDataFile(alloc, path, &records, &line_records, &branch_true, &branch_total, &stats) catch |e| switch (e) {
            error.OutOfMemory => return e,
            else => {
                // Unreadable file: count the whole file as invalid rather than
                // silently reporting partial coverage.
                stats.invalid_lines += 1;
            },
        };
        stats.files += 1;
    }
    stats.records = records.items.len;
    return .{
        .records = try records.toOwnedSlice(),
        .line_records = try line_records.toOwnedSlice(),
        .branch_true = try branch_true.toOwnedSlice(),
        .branch_total = try branch_total.toOwnedSlice(),
        .stats = stats,
    };
}

fn parseDataFile(alloc: Allocator, path: []const u8, records: *std.ArrayList(Record), line_records: *std.ArrayList(Record), branch_true: *std.ArrayList(BranchRecord), branch_total: *std.ArrayList(BranchRecord), stats: *ParseStats) !void {
    const data = try std.fs.cwd().readFileAlloc(alloc, path, 64 * 1024 * 1024);
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimRight(u8, raw, "\r");
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        if (trimmed[0] == '#') continue; // comment
        var fields: [4][]const u8 = undefined;
        var count: usize = 0;
        var fit = std.mem.splitScalar(u8, line, '\t');
        while (fit.next()) |field| {
            if (count < fields.len) fields[count] = std.mem.trim(u8, field, " \t\r");
            count += 1;
        }
        if (count != 4) {
            stats.invalid_lines += 1;
            continue;
        }
        const name = fields[0];
        const count_text = fields[1];
        const file = fields[2];
        const line_text = fields[3];
        if (std.mem.eql(u8, name, "@B") or std.mem.eql(u8, name, "@N")) {
            // M3-7 branch record: @B/@N <file> <line> <count>
            const b_file = count_text;
            const b_line_text = file;
            const b_count_text = line_text;
            if (b_file.len == 0) {
                stats.invalid_lines += 1;
                continue;
            }
            const b_count = std.fmt.parseInt(u64, b_count_text, 10) catch {
                stats.invalid_lines += 1;
                continue;
            };
            const b_line_u64 = std.fmt.parseInt(u64, b_line_text, 10) catch {
                stats.invalid_lines += 1;
                continue;
            };
            if (b_line_u64 == 0 or b_line_u64 > std.math.maxInt(u32)) {
                stats.invalid_lines += 1;
                continue;
            }
            const rec = BranchRecord{ .file = b_file, .line = @intCast(b_line_u64), .count = b_count };
            if (std.mem.eql(u8, name, "@B")) {
                try branch_true.append(rec);
            } else {
                try branch_total.append(rec);
            }
            continue;
        }
        if (std.mem.eql(u8, name, "@L")) {
            // M3-6 line record: @L <file> <line> <count>
            const l_file = count_text;
            const l_line_text = file;
            const l_count_text = line_text;
            if (l_file.len == 0) {
                stats.invalid_lines += 1;
                continue;
            }
            const l_count = std.fmt.parseInt(u64, l_count_text, 10) catch {
                stats.invalid_lines += 1;
                continue;
            };
            const l_line_u64 = std.fmt.parseInt(u64, l_line_text, 10) catch {
                stats.invalid_lines += 1;
                continue;
            };
            if (l_line_u64 == 0 or l_line_u64 > std.math.maxInt(u32)) {
                stats.invalid_lines += 1;
                continue;
            }
            try line_records.append(.{
                .name = "@L",
                .count = l_count,
                .file = l_file,
                .line = @intCast(l_line_u64),
            });
            continue;
        }
        if (name.len == 0 or file.len == 0) {
            stats.invalid_lines += 1;
            continue;
        }
        const hit_count = std.fmt.parseInt(u64, count_text, 10) catch {
            stats.invalid_lines += 1;
            continue;
        };
        const line_num_u64 = std.fmt.parseInt(u64, line_text, 10) catch {
            stats.invalid_lines += 1;
            continue;
        };
        if (line_num_u64 == 0 or line_num_u64 > std.math.maxInt(u32)) {
            stats.invalid_lines += 1;
            continue;
        }
        try records.append(.{
            .name = name,
            .count = hit_count,
            .file = file,
            .line = @intCast(line_num_u64),
        });
    }
}

/// Sorted `z-cov*.txt` paths directly inside `dir` (no recursion).
pub fn collectDefaultFiles(alloc: Allocator, dir: []const u8) ![][]const u8 {
    var out = std.ArrayList([]const u8).init(alloc);
    var d = openDir(dir) catch return out.toOwnedSlice();
    defer d.close();
    var it = d.iterate();
    while (it.next() catch null) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.startsWith(u8, entry.name, default_pattern_prefix)) continue;
        if (!std.mem.endsWith(u8, entry.name, default_pattern_suffix)) continue;
        try out.append(try std.fs.path.join(alloc, &.{ dir, entry.name }));
    }
    sortStrings(out.items);
    return out.toOwnedSlice();
}

fn openDir(path: []const u8) !std.fs.Dir {
    if (std.fs.path.isAbsolute(path)) return std.fs.openDirAbsolute(path, .{ .iterate = true });
    return std.fs.cwd().openDir(path, .{ .iterate = true });
}

// ===========================================================================
// Aggregation
// ===========================================================================

const FileBuilder = struct {
    file: []const u8,
    functions: std.ArrayList(FunctionCoverage),
    lines: std.ArrayList(LineCoverage),
    fn_index: std.StringHashMap(usize),
    line_index: std.AutoHashMap(u32, usize),

    fn init(alloc: Allocator, file: []const u8) FileBuilder {
        return .{
            .file = file,
            .functions = std.ArrayList(FunctionCoverage).init(alloc),
            .lines = std.ArrayList(LineCoverage).init(alloc),
            .fn_index = std.StringHashMap(usize).init(alloc),
            .line_index = std.AutoHashMap(u32, usize).init(alloc),
        };
    }
};

const BranchBuilder = struct {
    lines: std.ArrayList(BranchCoverage),

    fn init(alloc: Allocator) BranchBuilder {
        return .{ .lines = std.ArrayList(BranchCoverage).init(alloc) };
    }
    fn findOrAdd(self: *BranchBuilder, line: u32) !usize {
        for (self.lines.items, 0..) |b, i| {
            if (b.line == line) return i;
        }
        try self.lines.append(.{ .line = line, .true_count = 0, .total_count = 0 });
        return self.lines.items.len - 1;
    }
    fn addTotal(self: *BranchBuilder, line: u32, count: u64) !void {
        const i = try self.findOrAdd(line);
        self.lines.items[i].total_count +|= count;
    }
    fn addTrue(self: *BranchBuilder, line: u32, count: u64) !void {
        const i = try self.findOrAdd(line);
        self.lines.items[i].true_count +|= count;
    }
    fn finish(self: *BranchBuilder, alloc: Allocator) ![]BranchCoverage {
        // Sort by line for deterministic lcov output.
        const items = self.lines.items;
        var i: usize = 1;
        while (i < items.len) : (i += 1) {
            const cur = items[i];
            var j = i;
            while (j > 0 and cur.line < items[j - 1].line) : (j -= 1) items[j] = items[j - 1];
            items[j] = cur;
        }
        for (items) |*b| {
            if (b.total_count < b.true_count) b.total_count = b.true_count;
        }
        return alloc.dupe(BranchCoverage, items);
    }
};

pub fn buildCoverage(alloc: Allocator, records: []const Record, line_records: []const Record, branch_true: []const BranchRecord, branch_total: []const BranchRecord) ![]FileCoverage {
    var builders = std.ArrayList(FileBuilder).init(alloc);
    var file_index = std.StringHashMap(usize).init(alloc);
    for (records) |rec| {
        const idx = file_index.get(rec.file) orelse blk: {
            const new_idx = builders.items.len;
            try builders.append(FileBuilder.init(alloc, rec.file));
            try file_index.put(rec.file, new_idx);
            break :blk new_idx;
        };
        var fb = &builders.items[idx];
        if (fb.fn_index.get(rec.name)) |fi| {
            const f = &fb.functions.items[fi];
            f.hits +|= rec.count;
            if (rec.line < f.line) f.line = rec.line;
        } else {
            try fb.fn_index.put(rec.name, fb.functions.items.len);
            try fb.functions.append(.{ .name = rec.name, .line = rec.line, .hits = rec.count });
        }
        // Function-declaration lines are only used as a fallback when the build
        // emitted explicit `@L` line counters (M3-6); otherwise they provide the
        // historical function-level "line" approximation.
        if (line_records.len == 0) {
            if (fb.line_index.get(rec.line)) |li| {
                fb.lines.items[li].hits +|= rec.count;
            } else {
                try fb.line_index.put(rec.line, fb.lines.items.len);
                try fb.lines.append(.{ .line = rec.line, .hits = rec.count });
            }
        }
    }
    for (line_records) |lr| {
        const idx = file_index.get(lr.file) orelse blk: {
            const new_idx = builders.items.len;
            try builders.append(FileBuilder.init(alloc, lr.file));
            try file_index.put(lr.file, new_idx);
            break :blk new_idx;
        };
        var fb = &builders.items[idx];
        if (fb.line_index.get(lr.line)) |li| {
            fb.lines.items[li].hits +|= lr.count;
        } else {
            try fb.line_index.put(lr.line, fb.lines.items.len);
            try fb.lines.append(.{ .line = lr.line, .hits = lr.count });
        }
    }

    // M3-7: join @B/@N by (file,line) into branch coverage per file builder.
    var br_builders = std.StringHashMap(BranchBuilder).init(alloc);
    for (branch_total) |bt| {
        const gop = try br_builders.getOrPut(bt.file);
        if (!gop.found_existing) gop.value_ptr.* = BranchBuilder.init(alloc);
        try gop.value_ptr.addTotal(bt.line, bt.count);
    }
    for (branch_true) |bt| {
        const gop = try br_builders.getOrPut(bt.file);
        if (!gop.found_existing) gop.value_ptr.* = BranchBuilder.init(alloc);
        try gop.value_ptr.addTrue(bt.line, bt.count);
    }

    var files = std.ArrayList(FileCoverage).init(alloc);
    for (builders.items) |*fb| {
        sortFunctions(fb.functions.items);
        sortLines(fb.lines.items);
        var fn_hit: usize = 0;
        for (fb.functions.items) |f| {
            if (f.hits != 0) fn_hit += 1;
        }
        var line_hit: usize = 0;
        for (fb.lines.items) |l| {
            if (l.hits != 0) line_hit += 1;
        }
        // Capture counts before `toOwnedSlice()` empties the ArrayLists.
        const fn_found = fb.functions.items.len;
        const line_found = fb.lines.items.len;
        const functions = try fb.functions.toOwnedSlice();
        const lines = try fb.lines.toOwnedSlice();
        var branches: []BranchCoverage = &.{};
        var br_found: usize = 0;
        var br_hit: usize = 0;
        if (br_builders.getPtr(fb.file)) |bb| {
            const brs = try bb.finish(alloc);
            branches = brs;
            br_found = branches.len * 2;
            for (branches) |b| {
                if (b.true_count != 0) br_hit += 1;
                if (b.total_count > b.true_count) br_hit += 1;
            }
        }
        try files.append(.{
            .file = fb.file,
            .functions = functions,
            .lines = lines,
            .branches = branches,
            .fn_found = fn_found,
            .fn_hit = fn_hit,
            .line_found = line_found,
            .line_hit = line_hit,
            .br_found = br_found,
            .br_hit = br_hit,
        });
    }
    // Deterministic file order.
    var i: usize = 1;
    while (i < files.items.len) : (i += 1) {
        const cur = files.items[i];
        var j = i;
        while (j > 0 and std.mem.lessThan(u8, cur.file, files.items[j - 1].file)) : (j -= 1) {
            files.items[j] = files.items[j - 1];
        }
        files.items[j] = cur;
    }
    return files.toOwnedSlice();
}

// ===========================================================================
// lcov / summary rendering
// ===========================================================================

pub fn buildLcov(alloc: Allocator, files: []const FileCoverage) ![]u8 {
    var out = std.ArrayList(u8).init(alloc);
    const w = out.writer();
    try w.writeAll("TN:\n");
    for (files) |fc| {
        try w.print("SF:{s}\n", .{fc.file});
        for (fc.functions) |f| try w.print("FN:{d},{s}\n", .{ f.line, f.name });
        for (fc.functions) |f| try w.print("FNDA:{d},{s}\n", .{ f.hits, f.name });
        try w.print("FNF:{d}\nFNH:{d}\n", .{ fc.fn_found, fc.fn_hit });
        for (fc.lines) |l| try w.print("DA:{d},{d}\n", .{ l.line, l.hits });
        try w.print("LF:{d}\nLH:{d}\n", .{ fc.line_found, fc.line_hit });
        for (fc.branches) |b| {
            const false_count = if (b.total_count > b.true_count) b.total_count - b.true_count else 0;
            if (b.total_count == 0) {
                try w.print("BRDA:{d},0,0,-\nBRDA:{d},0,1,-\n", .{ b.line, b.line });
            } else {
                try w.print("BRDA:{d},0,0,{d}\nBRDA:{d},0,1,{d}\n", .{ b.line, b.true_count, b.line, false_count });
            }
        }
        try w.print("BRF:{d}\nBRH:{d}\n", .{ fc.br_found, fc.br_hit });
        try w.writeAll("end_of_record\n");
    }
    return out.toOwnedSlice();
}

pub fn buildSummary(alloc: Allocator, files: []const FileCoverage) ![]u8 {
    var out = std.ArrayList(u8).init(alloc);
    const w = out.writer();
    try w.writeAll("coverage summary (functions):\n");
    var total_found: usize = 0;
    var total_hit: usize = 0;
    for (files) |fc| {
        total_found += fc.fn_found;
        total_hit += fc.fn_hit;
        try w.print("  {s}: total={d} hit={d} (", .{ fc.file, fc.fn_found, fc.fn_hit });
        try writePercent(w, fc.fn_hit, fc.fn_found);
        try w.writeAll(")\n");
    }
    try w.print("  total: total={d} hit={d} (", .{ total_found, total_hit });
    try writePercent(w, total_hit, total_found);
    try w.writeAll(")\n");
    return out.toOwnedSlice();
}

fn writePercent(w: anytype, hit: usize, total: usize) !void {
    if (total == 0) {
        try w.writeAll("0.0%");
        return;
    }
    const pct = 100.0 * @as(f64, @floatFromInt(hit)) / @as(f64, @floatFromInt(total));
    try w.print("{d:.1}%", .{pct});
}

// ===========================================================================
// Small helpers
// ===========================================================================

fn sortStrings(items: [][]const u8) void {
    var i: usize = 1;
    while (i < items.len) : (i += 1) {
        const cur = items[i];
        var j = i;
        while (j > 0 and std.mem.lessThan(u8, cur, items[j - 1])) : (j -= 1) {
            items[j] = items[j - 1];
        }
        items[j] = cur;
    }
}

fn sortFunctions(items: []FunctionCoverage) void {
    var i: usize = 1;
    while (i < items.len) : (i += 1) {
        const cur = items[i];
        var j = i;
        while (j > 0) : (j -= 1) {
            const prev = items[j - 1];
            if (cur.line > prev.line) break;
            if (cur.line == prev.line and !std.mem.lessThan(u8, cur.name, prev.name)) break;
            items[j] = prev;
        }
        items[j] = cur;
    }
}

fn sortLines(items: []LineCoverage) void {
    var i: usize = 1;
    while (i < items.len) : (i += 1) {
        const cur = items[i];
        var j = i;
        while (j > 0 and cur.line < items[j - 1].line) : (j -= 1) {
            items[j] = items[j - 1];
        }
        items[j] = cur;
    }
}

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

const Capture = struct {
    out_buf: std.ArrayList(u8),
    err_buf: std.ArrayList(u8),

    fn init(alloc: Allocator) Capture {
        return .{ .out_buf = std.ArrayList(u8).init(alloc), .err_buf = std.ArrayList(u8).init(alloc) };
    }
};

fn writeRel(tmp: *std.testing.TmpDir, rel: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(rel)) |parent| try tmp.dir.makePath(parent);
    try tmp.dir.writeFile(.{ .sub_path = rel, .data = data });
}

fn absOf(tmp: *std.testing.TmpDir, alloc: Allocator, rel: []const u8) ![]const u8 {
    const root = try tmp.dir.realpathAlloc(alloc, ".");
    if (rel.len == 0) return root;
    return std.fs.path.join(alloc, &.{ root, rel });
}

test "coverage: parse valid and invalid lines" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeRel(
        &tmp,
        "z-cov1.txt",
        "# comment line\n" ++
            "main\t3\tsrc/main.z\t1\n" ++
            "helper\t0\tsrc/main.z\t7\n" ++
            "\n" ++
            "run\t2\tsrc/lib.z\t10\n" ++
            "bad-line-without-tabs\n" ++
            "missing\t1\n" ++
            "neg\t-1\tsrc/a.z\t2\n" ++
            "zeroline\t1\tsrc/a.z\t0\n" ++
            "extra\t1\tsrc/a.z\t2\textra\n" ++
            "\n",
    );
    const path = try absOf(&tmp, a, "z-cov1.txt");
    const parsed = try parseDataFiles(a, &.{path});
    try testing.expectEqual(@as(usize, 3), parsed.records.len);
    try testing.expectEqual(@as(usize, 5), parsed.stats.invalid_lines);
    try testing.expectEqualStrings("main", parsed.records[0].name);
    try testing.expectEqual(@as(u64, 3), parsed.records[0].count);
    try testing.expectEqualStrings("src/main.z", parsed.records[0].file);
    try testing.expectEqual(@as(u32, 1), parsed.records[0].line);
    try testing.expectEqual(@as(u32, 10), parsed.records[2].line);
}

test "coverage: CRLF data and empty/comment-only files" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeRel(&tmp, "z-cov-crlf.txt", "fn1\t2\tsrc/x.z\t3\r\nfn2\t0\tsrc/x.z\t4\r\n");
    try writeRel(&tmp, "z-cov-empty.txt", "");
    try writeRel(&tmp, "z-cov-comments.txt", "# only comments\n\n");
    const p1 = try absOf(&tmp, a, "z-cov-crlf.txt");
    const p2 = try absOf(&tmp, a, "z-cov-empty.txt");
    const p3 = try absOf(&tmp, a, "z-cov-comments.txt");
    const parsed = try parseDataFiles(a, &.{ p1, p2, p3 });
    try testing.expectEqual(@as(usize, 2), parsed.records.len);
    try testing.expectEqual(@as(usize, 0), parsed.stats.invalid_lines);
    try testing.expectEqual(@as(usize, 3), parsed.stats.files);
}

test "coverage: lcov output groups functions/lines and aggregates duplicates" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeRel(
        &tmp,
        "z-cov.txt",
        "main\t3\ta.z\t1\n" ++
            "main\t2\ta.z\t1\n" ++
            "helper\t0\ta.z\t3\n" ++
            "main\t1\ta.z\t2\n" ++
            "run\t1\tb.z\t10\n",
    );
    const path = try absOf(&tmp, a, "z-cov.txt");
    const parsed = try parseDataFiles(a, &.{path});
    const files = try buildCoverage(a, parsed.records, parsed.line_records, parsed.branch_true, parsed.branch_total);
    try testing.expectEqual(@as(usize, 2), files.len);
    try testing.expectEqualStrings("a.z", files[0].file);
    try testing.expectEqual(@as(usize, 2), files[0].fn_found);
    try testing.expectEqual(@as(usize, 1), files[0].fn_hit);
    try testing.expectEqual(@as(usize, 3), files[0].line_found);
    try testing.expectEqual(@as(usize, 2), files[0].line_hit);
    const lcov = try buildLcov(a, files);
    const expected =
        \\TN:
        \\SF:a.z
        \\FN:1,main
        \\FN:3,helper
        \\FNDA:6,main
        \\FNDA:0,helper
        \\FNF:2
        \\FNH:1
        \\DA:1,5
        \\DA:2,1
        \\DA:3,0
        \\LF:3
        \\LH:2
        \\BRF:0
        \\BRH:0
        \\end_of_record
        \\SF:b.z
        \\FN:10,run
        \\FNDA:1,run
        \\FNF:1
        \\FNH:1
        \\DA:10,1
        \\LF:1
        \\LH:1
        \\BRF:0
        \\BRH:0
        \\end_of_record
        \\
    ;
    try testing.expectEqualStrings(expected, lcov);
    try testing.expect(std.mem.endsWith(u8, lcov, "end_of_record\n"));
}

test "coverage: @B/@N branch records produce BRDA/BRF/BRH" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeRel(
        &tmp,
        "z-cov.txt",
        "main\t1\ta.z\t1\n" ++
            "@L\ta.z\t2\t2\n" ++
            "@B\ta.z\t3\t1\n" ++
            "@N\ta.z\t3\t3\n" ++
            "@B\ta.z\t4\t0\n" ++
            "@N\ta.z\t4\t0\n",
    );
    const path = try absOf(&tmp, a, "z-cov.txt");
    const parsed = try parseDataFiles(a, &.{path});
    try testing.expectEqual(@as(usize, 2), parsed.branch_true.len);
    try testing.expectEqual(@as(usize, 2), parsed.branch_total.len);
    const files = try buildCoverage(a, parsed.records, parsed.line_records, parsed.branch_true, parsed.branch_total);
    try testing.expectEqual(@as(usize, 1), files.len);
    try testing.expectEqual(@as(usize, 2), files[0].branches.len);
    try testing.expectEqual(@as(usize, 4), files[0].br_found);
    // line 3: one true, two false => both branches hit; line 4: not executed.
    try testing.expectEqual(@as(usize, 2), files[0].br_hit);
    const lcov = try buildLcov(a, files);
    try testing.expect(std.mem.indexOf(u8, lcov, "BRDA:3,0,0,1") != null);
    try testing.expect(std.mem.indexOf(u8, lcov, "BRDA:3,0,1,2") != null);
    try testing.expect(std.mem.indexOf(u8, lcov, "BRDA:4,0,0,-") != null);
    try testing.expect(std.mem.indexOf(u8, lcov, "BRF:4") != null);
    try testing.expect(std.mem.indexOf(u8, lcov, "BRH:2") != null);
}

test "coverage: summary percentages (functions) and empty coverage" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeRel(
        &tmp,
        "z-cov.txt",
        "main\t3\ta.z\t1\n" ++
            "helper\t0\ta.z\t3\n" ++
            "run\t1\tb.z\t10\n",
    );
    const path = try absOf(&tmp, a, "z-cov.txt");
    const parsed = try parseDataFiles(a, &.{path});
    const files = try buildCoverage(a, parsed.records, parsed.line_records, parsed.branch_true, parsed.branch_total);
    const summary = try buildSummary(a, files);
    const expected =
        \\coverage summary (functions):
        \\  a.z: total=2 hit=1 (50.0%)
        \\  b.z: total=1 hit=1 (100.0%)
        \\  total: total=3 hit=2 (66.7%)
        \\
    ;
    try testing.expectEqualStrings(expected, summary);
    // Empty coverage still renders a zero total (report() exits 2 earlier).
    const empty_files = try buildCoverage(a, &.{}, &.{}, &.{}, &.{});
    try testing.expectEqual(@as(usize, 0), empty_files.len);
    try testing.expectEqualStrings("TN:\n", try buildLcov(a, empty_files));
    const empty_summary = try buildSummary(a, empty_files);
    try testing.expectEqualStrings(
        "coverage summary (functions):\n  total: total=0 hit=0 (0.0%)\n",
        empty_summary,
    );
}

test "coverage: report writes lcov + summary and handles no-data errors" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeRel(&tmp, "data/z-cov1.txt", "main\t3\tsrc/main.z\t1\nhelper\t0\tsrc/main.z\t3\n");
    const data_dir = try absOf(&tmp, a, "data");
    const out_path = try absOf(&tmp, a, "coverage.info");
    var cap = Capture.init(a);
    const rc = try report(a, &.{ "--out", out_path, "--summary", data_dir }, cap.out_buf.writer(), cap.err_buf.writer());
    try testing.expectEqual(@as(u8, 0), rc);
    const lcov = try tmp.dir.readFileAlloc(a, "coverage.info", 1 << 20);
    try testing.expect(std.mem.indexOf(u8, lcov, "SF:src/main.z") != null);
    try testing.expect(std.mem.indexOf(u8, lcov, "FNDA:3,main") != null);
    try testing.expect(std.mem.indexOf(u8, cap.out_buf.items, "coverage summary (functions):") != null);
    try testing.expect(std.mem.indexOf(u8, cap.out_buf.items, "src/main.z: total=2 hit=1 (50.0%)") != null);

    // No data files in an explicitly supplied directory -> exit 2.
    var empty_dir = std.testing.tmpDir(.{});
    defer empty_dir.cleanup();
    const empty_path = try empty_dir.dir.realpathAlloc(a, ".");
    var cap2 = Capture.init(a);
    const rc2 = try report(a, &.{empty_path}, cap2.out_buf.writer(), cap2.err_buf.writer());
    try testing.expectEqual(@as(u8, 2), rc2);
    try testing.expect(std.mem.indexOf(u8, cap2.err_buf.items, "no coverage data files") != null);

    // Missing explicit path -> exit 1.
    var cap3 = Capture.init(a);
    const missing = try absOf(&tmp, a, "does-not-exist.txt");
    const rc3 = try report(a, &.{missing}, cap3.out_buf.writer(), cap3.err_buf.writer());
    try testing.expectEqual(@as(u8, 1), rc3);

    // Existing file with only malformed lines -> exit 2 (no valid records),
    // with a warning about skipped lines.
    try writeRel(&tmp, "bad/z-cov-bad.txt", "not-a-tab-line\n\n");
    const bad_path = try absOf(&tmp, a, "bad/z-cov-bad.txt");
    var cap4 = Capture.init(a);
    const rc4 = try report(a, &.{bad_path}, cap4.out_buf.writer(), cap4.err_buf.writer());
    try testing.expectEqual(@as(u8, 2), rc4);
    try testing.expect(std.mem.indexOf(u8, cap4.err_buf.items, "skipped 1 malformed line") != null);
    try testing.expect(std.mem.indexOf(u8, cap4.err_buf.items, "no valid coverage records") != null);
}

test "coverage: clean removes only default z-cov*.txt files" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeRel(&tmp, "z-cov1.txt", "a\t1\tf.z\t1\n");
    try writeRel(&tmp, "z-cov2.txt", "b\t1\tf.z\t2\n");
    try writeRel(&tmp, "other.txt", "keep\n");
    try writeRel(&tmp, "z-cov3.log", "keep\n");
    try tmp.dir.makePath("sub");
    try writeRel(&tmp, "sub/z-cov4.txt", "keep nested\n");
    const dir = try absOf(&tmp, a, "");
    const removed = try cleanDir(a, dir);
    try testing.expectEqual(@as(usize, 2), removed);
    try testing.expectError(error.FileNotFound, tmp.dir.access("z-cov1.txt", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.access("z-cov2.txt", .{}));
    _ = try tmp.dir.access("other.txt", .{});
    _ = try tmp.dir.access("z-cov3.log", .{});
    _ = try tmp.dir.access("sub/z-cov4.txt", .{}); // no recursion
    try testing.expectEqual(@as(usize, 0), try cleanDir(a, dir));
}

test "coverage: run dispatch (report/clean/unknown) and options" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeRel(&tmp, "z-cov1.txt", "main\t1\tsrc/main.z\t1\n");
    const dir = try absOf(&tmp, a, "");
    const out_path = try absOf(&tmp, a, "out.info");
    var cap = Capture.init(a);
    const rc = try run(a, &.{ "report", "--out", out_path, dir }, cap.out_buf.writer(), cap.err_buf.writer());
    try testing.expectEqual(@as(u8, 0), rc);
    try testing.expect((try tmp.dir.readFileAlloc(a, "out.info", 1 << 20)).len != 0);

    var cap2 = Capture.init(a);
    try testing.expectEqual(@as(u8, 2), try run(a, &.{"nonsense"}, cap2.out_buf.writer(), cap2.err_buf.writer()));
    try testing.expect(std.mem.indexOf(u8, cap2.err_buf.items, "unknown subcommand") != null);

    var cap3 = Capture.init(a);
    try testing.expectEqual(@as(u8, 2), try run(a, &.{ "report", "--bogus" }, cap3.out_buf.writer(), cap3.err_buf.writer()));
    try testing.expect(std.mem.indexOf(u8, cap3.err_buf.items, "unknown option") != null);

    var cap4 = Capture.init(a);
    try testing.expectEqual(@as(u8, 2), try run(a, &.{ "report", "--out" }, cap4.out_buf.writer(), cap4.err_buf.writer()));
    try testing.expect(std.mem.indexOf(u8, cap4.err_buf.items, "missing value for --out") != null);

    // Clean through the CLI requires the target directory to be the cwd.
    const original = try std.fs.cwd().realpathAlloc(a, ".");
    defer std.process.changeCurDir(original) catch {};
    try std.process.changeCurDir(dir);
    var cap5 = Capture.init(a);
    const rc5 = try run(a, &.{"clean"}, cap5.out_buf.writer(), cap5.err_buf.writer());
    try testing.expectEqual(@as(u8, 0), rc5);
    try testing.expect(std.mem.indexOf(u8, cap5.out_buf.items, "removed 1 coverage data file(s)") != null);
    try testing.expectError(error.FileNotFound, tmp.dir.access("z-cov1.txt", .{}));
}

test "coverage: parsePercent accepts 0..100 and rejects invalid values" {
    try testing.expectEqual(@as(f64, 60.0), try parsePercent("60"));
    try testing.expectEqual(@as(f64, 60.5), try parsePercent("60.5"));
    try testing.expectEqual(@as(f64, 0.0), try parsePercent("0"));
    try testing.expectEqual(@as(f64, 100.0), try parsePercent("100"));
    try testing.expectError(error.InvalidPercent, parsePercent("abc"));
    try testing.expectError(error.InvalidPercent, parsePercent("-1"));
    try testing.expectError(error.InvalidPercent, parsePercent("100.1"));
    try testing.expectError(error.InvalidPercent, parsePercent("nan"));
    try testing.expectError(error.InvalidPercent, parsePercent("inf"));
}

test "coverage: report fails below --min-lines/--min-functions with measured values" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeRel(&tmp, "data/z-cov1.txt", "used\t1\tsrc/a.z\t1\nnever\t0\tsrc/a.z\t2\n" ++
        "@L\tsrc/a.z\t1\t1\n@L\tsrc/a.z\t2\t0\n");
    const data_dir = try absOf(&tmp, a, "data");
    var cap = Capture.init(a);
    const rc = try report(a, &.{ "--min-lines", "60", "--min-functions", "60", data_dir }, cap.out_buf.writer(), cap.err_buf.writer());
    try testing.expectEqual(@as(u8, 1), rc);
    try testing.expect(std.mem.indexOf(u8, cap.out_buf.items, "coverage gate: functions 50.0% (1/2) min 60.0% FAIL") != null);
    try testing.expect(std.mem.indexOf(u8, cap.out_buf.items, "coverage gate: lines 50.0% (1/2) min 60.0% FAIL") != null);
    try testing.expect(std.mem.indexOf(u8, cap.err_buf.items, "coverage below threshold") != null);
}

test "coverage: report passes when thresholds are met (inclusive)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeRel(&tmp, "data/z-cov1.txt", "used\t2\tsrc/a.z\t1\n@L\tsrc/a.z\t1\t2\n");
    const data_dir = try absOf(&tmp, a, "data");
    var cap = Capture.init(a);
    const rc = try report(a, &.{ "--min-lines", "100", "--min-functions=100", data_dir }, cap.out_buf.writer(), cap.err_buf.writer());
    try testing.expectEqual(@as(u8, 0), rc);
    try testing.expect(std.mem.indexOf(u8, cap.out_buf.items, "coverage gate: functions 100.0% (1/1) min 100.0% PASS") != null);
    try testing.expect(std.mem.indexOf(u8, cap.out_buf.items, "coverage gate: lines 100.0% (1/1) min 100.0% PASS") != null);
    try testing.expect(cap.err_buf.items.len == 0);
}

test "coverage: threshold options keep no-data exit code 2 and invalid values exit 2" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var empty_dir = std.testing.tmpDir(.{});
    defer empty_dir.cleanup();
    const empty_path = try empty_dir.dir.realpathAlloc(a, ".");
    var cap = Capture.init(a);
    try testing.expectEqual(@as(u8, 2), try report(a, &.{ "--min-lines", "60", empty_path }, cap.out_buf.writer(), cap.err_buf.writer()));
    try testing.expect(std.mem.indexOf(u8, cap.err_buf.items, "no coverage data files") != null);

    var cap2 = Capture.init(a);
    try testing.expectEqual(@as(u8, 2), try report(a, &.{ "--min-lines", "101", empty_path }, cap2.out_buf.writer(), cap2.err_buf.writer()));
    try testing.expect(std.mem.indexOf(u8, cap2.err_buf.items, "invalid --min-lines") != null);

    var cap3 = Capture.init(a);
    try testing.expectEqual(@as(u8, 2), try report(a, &.{"--min-functions"}, cap3.out_buf.writer(), cap3.err_buf.writer()));
    try testing.expect(std.mem.indexOf(u8, cap3.err_buf.items, "missing value for --min-functions") != null);
}
