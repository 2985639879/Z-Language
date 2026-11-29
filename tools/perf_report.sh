#!/bin/sh
# 性能记分板：参考通道（C）vs 自举通道（--cc=self），同分钟**交错** A/B，取 min-of-5。
# 用法：sh tools/perf_report.sh
set -u
ROOT=$(pwd)
Z="$ROOT/zig-out/bin/z"
TMP="$ROOT/.tmp/perf"
mkdir -p "$TMP"

bench() {
    name=$1
    src=$2
    n=$3
    "$Z" build "$src" -o "$TMP/$name.ref" >/dev/null 2>&1 || { echo "$name: ref build failed"; return; }
    "$Z" build --cc=self "$src" -o "$TMP/$name.self" >/dev/null 2>&1 || { echo "$name: self refused"; return; }
    chmod +x "$TMP/$name.ref" "$TMP/$name.self" 2>/dev/null
    rmin=999999
    smin=999999
    i=0
    while [ "$i" -lt "$n" ]; do
        t0=$(date +%s%N)
        "$TMP/$name.ref" >/dev/null 2>&1
        t1=$(date +%s%N)
        t2=$(date +%s%N)
        "$TMP/$name.self" >/dev/null 2>&1
        t3=$(date +%s%N)
        r=$(( (t1 - t0) / 1000000 ))
        s=$(( (t3 - t2) / 1000000 ))
        [ "$r" -lt "$rmin" ] && rmin=$r
        [ "$s" -lt "$smin" ] && smin=$s
        i=$((i + 1))
    done
    if [ "$rmin" -lt 1 ]; then
        ratio="n/a"
    else
        ratio=$(awk "BEGIN{printf \"%.2f\", $smin/$rmin}")
    fi
    printf '%-22s ref %5s ms | self %5s ms | %sx\n' "$name" "$rmin" "$smin" "$ratio"
}

mk() { cat > "$TMP/$1"; }
mk b1.z <<'Z'
module main;
import std.io;
fn main() -> i32 { var s: i64 = 0; var i: i64 = 0; while (i < 20000000) { s = s + i; i += 1; } io.print_int(s); io.newline(); return 0; }
Z
mk b2.z <<'Z'
module main;
import std.io;
fn main() -> i32 { var s: i64 = 0; var i: i64 = 0; while (i < 20000000) { s = s + 3; i += 1; } io.print_int(s); io.newline(); return 0; }
Z
mk b3.z <<'Z'
module main;
import std.io;
fn main() -> i32 { var s: i64 = 0; var i: i64 = 0; while (i < 20000000) { s = s + 2 * i; i += 1; } io.print_int(s); io.newline(); return 0; }
Z
mk b4.z <<'Z'
module main;
import std.io;
fn main() -> i32 { var k: i64 = 5; var s: i64 = 0; var i: i64 = 0; while (i < 20000000) { s = s + k; i += 1; } io.print_int(s); io.newline(); return 0; }
Z
mk b5.z <<'Z'
module main;
import std.io;
fn fib(n: i64) -> i64 { if (n < 2) { return n; } return fib(n - 1) + fib(n - 2); }
fn main() -> i32 { io.print_int(fib(30)); io.newline(); return 0; }
Z

echo "== 性能记分板（交错 A/B，min-of-5；<1.00x = 自举更快） =="
bench sum_i        "$TMP/b1.z" 5
bench sum_const    "$TMP/b2.z" 5
bench sum_weighted "$TMP/b3.z" 5
bench sum_inv      "$TMP/b4.z" 5
bench fib30        "$TMP/b5.z" 5
