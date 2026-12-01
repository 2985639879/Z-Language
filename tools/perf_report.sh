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
fn main() -> i32 { io.print_int(fib(35)); io.newline(); return 0; }
Z
# `s += i*i`（闭式变体 6，附 644）：平方和的中间量长得比结果快，所以静态上界只到
# N = 1.5e6（见 std/selfexpr.z 的 RX_SQ_NMAX）；跑 4 条这样的循环，把它抬到 6e6 轮，
# 免得被进程启动时间淹没。四条各自 ≤ 1.13e18，加起来 4.5e18 仍在 i64 里。
mk b6.z <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var a: i64 = 0;
    var i: i64 = 0;
    while (i < 1500000) { a = a + i * i; i += 1; }
    var b: i64 = 0;
    var j: i64 = 0;
    while (j < 1500000) { b = b + j * j; j += 1; }
    var c: i64 = 0;
    var k: i64 = 0;
    while (k < 1500000) { c = c + k * k; k += 1; }
    var d: i64 = 0;
    var m: i64 = 0;
    while (m < 1500000) { d = d + m * m; m += 1; }
    io.print_int(a + b + c + d);
    io.newline();
    return 0;
}
Z

# `p = p * 2`（闭式变体 7，附 647）：倍增的"真实"轮数被宽度卡死在 <= 63 轮，
# 所以长跑只能靠 `p = 0`（恒 0、任意 cnt 都不陷阱）。这里跑 2000 万轮，闭式是 O(1)。
# 注意 `p` 的初值必须**对 C 编译器不透明**：写死 `var p: i64 = 0` 时 clang 会
# 证明 `p ≡ 0` 把整个循环当死代码删掉（实测参考侧只剩 ~3ms 启动时间，比分毫无意义）。
# `proc_argc() - 1` 在运行期恒为 0（无参数），但编译器证不出来 ⇒ 参考必须真跑 2e7 轮。
mk b7.z <<'Z'
module main;
import std.io;
import std.process;
fn main() -> i32 {
    var p: i64 = (process.proc_argc() as i64) - 1;
    var i: i64 = 0;
    while (i < 20000000) { p = p * 2; i += 1; }
    io.print_int(p);
    io.newline();
    return 0;
}
Z

echo "== 性能记分板（交错 A/B，min-of-5；<1.00x = 自举更快） =="
bench sum_i        "$TMP/b1.z" 5
bench sum_const    "$TMP/b2.z" 5
bench sum_weighted "$TMP/b3.z" 5
bench sum_inv      "$TMP/b4.z" 5
bench sum_sq       "$TMP/b6.z" 5
bench sum_pow2     "$TMP/b7.z" 5
bench fib35        "$TMP/b5.z" 5
