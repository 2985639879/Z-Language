// M3-4 §8.2 Zig std baseline: std.mem.indexOfPos on the same deterministic
// corpus/needle set as benchmarks/text_search/run.sh (Z SIMD vs Zig std).
//
// Corpus: 256 KiB, LCG(seed=20260101) over "a-z " (identical to
// benchmarks/text_search/bench_driver.py), with one uppercase needle patched
// at 3/4 of the corpus (needles are uppercase, corpus lowercase: no accidental
// hits). Pattern lengths 2..64; ITERS full-corpus scans per pattern.
//
// Anti-elision: the scan start varies per iteration (k & 7), every returned
// offset is checked against the expected position and accumulated into
// hits/checksum which are printed, so the search cannot be hoisted out of the
// loop. Timing is internal (std.time.Timer, ns) for diagnostics; the driver
// script also times the process externally for comparability with the Z side.
//
// Build (Zig 0.14.1): zig build-exe zig_baseline.zig -O ReleaseFast

const std = @import("std");

const CORPUS_BYTES: usize = 256 * 1024;
const SEED: u64 = 20260101;
const ALPHABET = "abcdefghijklmnopqrstuvwxyz ";
const NEEDLE_ALPHABET = "ZQXJKVBPY";
const HIT_OFFSET: usize = (CORPUS_BYTES * 3) / 4;
const PATTERN_LENS = [_]usize{ 2, 3, 4, 8, 16, 64 };
const DEFAULT_ITERS: usize = 8000;

fn genCorpus(allocator: std.mem.Allocator, needle: []const u8) ![]u8 {
    const corpus = try allocator.alloc(u8, CORPUS_BYTES);
    var state: u64 = SEED;
    var i: usize = 0;
    while (i < CORPUS_BYTES) : (i += 1) {
        state = state *% 6364136223846793005 +% 1442695040888963407;
        corpus[i] = ALPHABET[(state >> 33) % ALPHABET.len];
    }
    for (needle, 0..) |b, j| corpus[HIT_OFFSET + j] = b;
    return corpus;
}

fn makeNeedle(len: usize, buf: []u8) []const u8 {
    var i: usize = 0;
    while (i < len) : (i += 1) buf[i] = NEEDLE_ALPHABET[i % NEEDLE_ALPHABET.len];
    return buf[0..len];
}

pub fn main() !void {
    const allocator = std.heap.page_allocator;
    const iters = DEFAULT_ITERS;
    const stdout = std.io.getStdOut().writer();
    var needle_buf: [64]u8 = undefined;

    // Optional argv[1] = single pattern length (for per-pattern external timing
    // by run_zig_baseline.sh); no argument runs the whole set.
    var only_len: usize = 0;
    var have_only = false;
    {
        var args = std.process.args();
        _ = args.skip();
        if (args.next()) |arg| {
            only_len = std.fmt.parseInt(usize, arg, 10) catch {
                std.debug.print("zig_baseline: invalid pattern length arg\n", .{});
                std.process.exit(2);
            };
            have_only = true;
        }
    }
    if (have_only) {
        var known = false;
        for (PATTERN_LENS) |n| {
            if (n == only_len) known = true;
        }
        if (!known) {
            std.debug.print("zig_baseline: unsupported pattern length {d}\n", .{only_len});
            std.process.exit(2);
        }
    }

    for (PATTERN_LENS) |n| {
        if (have_only and n != only_len) continue;
        const needle = makeNeedle(n, &needle_buf);
        const corpus = try genCorpus(allocator, needle);
        defer allocator.free(corpus);

        var hits: u64 = 0;
        var checksum: u64 = 0;

        var timer = try std.time.Timer.start();
        var k: usize = 0;
        while (k < iters) : (k += 1) {
            const off: usize = k & 7; // vary start: defeat loop-invariant hoisting
            const pos = std.mem.indexOfPos(u8, corpus, off, needle) orelse {
                std.debug.print("zig_baseline: no hit for len={d} at iter {d}\n", .{ n, k });
                std.process.exit(1);
            };
            if (pos != HIT_OFFSET) {
                std.debug.print("zig_baseline: wrong hit for len={d}: {d} != {d}\n",
                    .{ n, pos, HIT_OFFSET });
                std.process.exit(1);
            }
            hits += 1;
            checksum += @intCast(pos);
        }
        const elapsed_ns: f64 = @floatFromInt(timer.read());
        const ns_op = elapsed_ns / @as(f64, @floatFromInt(iters));
        const gbps = @as(f64, @floatFromInt(CORPUS_BYTES)) / (ns_op * 1e-9) / 1e9;

        try stdout.print(
            "{{\"tool\":\"zig_std_indexOfPos\",\"len\":{d},\"needle\":\"{s}\",\"iters\":{d}," ++
                "\"hits\":{d},\"checksum\":{d},\"internal_ns_op\":{d:.3},\"internal_gbps\":{d:.3}}}\n",
            .{ n, needle, iters, hits, checksum, ns_op, gbps },
        );

        if (hits != iters or checksum != @as(u64, iters) * HIT_OFFSET) {
            std.debug.print("zig_baseline: checksum mismatch len={d}\n", .{n});
            std.process.exit(1);
        }
    }
}
