#!/bin/sh
# 优化 pass **对抗性探针矩阵**（M3-289 附 657）。
#
# 目的：**找漏判**（静默错值 / 假陷阱 / 漏陷阱），不是加功能。矩阵是**内联**的
# （本文件自带全部探针源码，和 `tools/closedform_probe.sh` 一样是"一份脚本跑到底"）。
# 维度（前缀就是分类，汇总按判定统计）：
#   P1 循环寄存器提升的触发面（rx_try_while：5 种宽度 × 6 种运算 × 6 种条件 / 变量上界 /
#      步长 2 / 步长是变量 / 体内改循环变量 / 6 个变量 / 18 条语句）
#   P2 提升**判据的攻击**（体内调用 / break·continue·return / 数组元素写 / 结构体字段写 /
#      嵌套循环 / 双循环 / 不变量参与条件 / if·else-if 守卫 / 循环后同名复用 / 别名借用）
#   P3 宽度与溢出边界（各宽度 MAX / MAX-2 / MIN 起算的 `+ - *`、i8/i16/u8/u16 不提升、
#      计数器免检的正常面与攻击面、混合宽度）
#   P4 常量除数强度削减（2^k / 2^k±1 / 2^31-1 / 0 / 1 / -1 / 负数 / 变量；被除数取 MIN；
#      表达式边界 `x/7*2`、`(x/7)%3`、`x%7*7`；提升循环里的 `i/7`、`usize%64`）
#   P5 试探内联 fe_try_inline 的准入闸（形参宽度 i8…u64 / 0·1·2·3 个实参 /
#      可失败 `!T` / 结构体返回 / 体内多语句·if·调用 / 递归 / 实参是元素或调用 / 表达式边界）
#   P6 小 pass（`<=` 上界闭式、计数器免检的正常面、`@len` 作上界、`for` 遍历、切片 `@len`）
#   P7 复合赋值的除法（宽无符号 `u64/usize` 的 `/= %=`、除数为 0 / -1 / 负数 / 变量、
#      `MIN / -1`、提升循环里的 `s /= 7`、`s %= 7`）
#   P8 免检判据的更多形状（先自增后抬值 / 守卫里抬值 / 两次自增 / 只声明变量 / i32·u64 抬值）
#   P9 除数在循环体内 / 上界本身被改 / `for` 遍历各种元素宽度 / 内联实参形状
#
# 每个探针都是**同一份 `.z`**：参考通道（`z build`，C99+zig cc）编一次、自举通道
# （`z build --cc=self`，机器码后端）编一次，跑，比 `rc + stdout`（含 stderr —— 比任务
# 要求的"stdout + rc"更严：参考的 `z panic: ...` 行也必须逐字节相同）。
#
# 用法：
#   sh tools/opt_probe.sh                     # 默认 zig-out/bin/zself，超时 10s
#   sh tools/opt_probe.sh /tmp/zself_old      # 指定另一份自举后端（做"改动前"对照）
#   PROBE_TMO=30 sh tools/opt_probe.sh
#   PROBE_JOBS=8 sh tools/opt_probe.sh        # 并行编译数（默认 nproc）
#
# 判定口径（每行最后一列）：
#   OK          参考与自举 rc 相同、stdout 逐字节相同
#   WRONG       两边都正常结束但 stdout 不同（**静默错值**，必须为 0）
#   FALSETRAP   参考正常结束、我们陷阱（**误报**，必须为 0）
#   MISSINGTRAP 参考陷阱、我们正常结束（**漏掉陷阱**，必须为 0）
#   TIMEOUT     任一侧超时（rc=124）：必须在报告里逐条论证"语义正确、只是不可观测"
#   SELFREFUSE  参考编得出来、自举通道**拒绝**（具名 E0901）。既有的能力缺口，单独记账，
#               不计入失败（它不会产生错值）；但**新增**的拒绝要当作回归处理。
#   REFREJECT   参考通道自己编不出来 —— 没有可比对象，只记账
#   REFUSED-RAW 自举通道编译失败但**没有具名诊断**（零诊断失败 = 缺陷，单独记账）
#
# 每一行格式：`dim 名称 | ref rc+out | self rc+out | 判定`
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
Z="$ROOT/zig-out/bin/z"
SB=${1:-$ROOT/zig-out/bin/zself}
TMO=${PROBE_TMO:-10}
JOBS=${PROBE_JOBS:-$(nproc 2>/dev/null || echo 4)}
D="$ROOT/.tmp/optprobe"
rm -rf "$D"
mkdir -p "$D/src" "$D/ref" "$D/self"

if [ ! -x "$Z" ]; then echo "缺少 $Z（先 ./z build）" >&2; exit 2; fi
if [ ! -x "$SB" ]; then echo "缺少自举后端 $SB" >&2; exit 2; fi

n_all=0
# gen NAME  （源码走 stdin）
gen() {
    n_all=$((n_all + 1))
    safe=$(printf '%s' "$1" | tr -c 'A-Za-z0-9_.-' '_')
    id=$(printf '%03d-%s' "$n_all" "$safe")
    cat > "$D/src/$id.z"
    printf '%s\n' "$id" >> "$D/ids.txt"
}

echo "== 优化 pass 对抗性探针（self backend: $SB；超时 ${TMO}s；并行 $JOBS）=="
echo "--- 生成探针源码 ---"
# ======================= 以下就是内联的探针矩阵（362 条）=======================
# 每个 `gen NAME` 从 stdin 读一整份程序；NAME 前缀是维度（P1…P9 见文件头注释）。

# ---------------------------------------------------------------- P1：提升触发面
for ty in i64 i32 u32 u64 usize; do
    case $ty in
    i64) c="" ;;
    *) c=" as i64" ;;
    esac
    for k in add5 addi mul3 subi div7 mod7; do
        case $k in
        add5) b="s = s + 5; i += 1;" ;;
        addi) b="s = s + i; i += 1; s = s + 1;" ;;
        mul3) b="s = s * 3; i += 1;" ;;
        subi) b="s = s - i; i += 1;" ;;
        div7) b="s = s / 7; i += 1;" ;;
        mod7) b="s = s % 7; i += 1;" ;;
        esac
        gen "P1/$ty/$k" <<Z
module main;
import std.io;
fn main() -> i32 {
    var s: $ty = 3;
    var i: $ty = 0;
    while (i < 20) { $b }
    io.print_int(s$c);
    io.newline();
    io.print_int(i$c);
    io.newline();
    return 0;
}
Z
    done
done

# 条件形状：`<` `<=` `>` `>=` `!=` `==`（升/降两条方向）
for cond in "i <= 19" "i > 0" "i >= 1" "i != 20" "i == 20"; do
    case "$cond" in
    "i > 0" | "i >= 1")
        b="s = s + 2; i -= 1;"
        iv=20
        ;;
    "i == 20")
        b="s = s + 2; i += 1;"
        iv=0
        ;;
    *)
        b="s = s + 2; i += 1;"
        iv=0
        ;;
    esac
    gen "P1/cond/$cond/iv$iv" <<Z
module main;
import std.io;
fn main() -> i32 {
    var s: i64 = 0;
    var i: i64 = $iv;
    while ($cond) { $b }
    io.print_int(s);
    io.newline();
    io.print_int(i);
    io.newline();
    return 0;
}
Z
done

# 变量上界 / 步长 2 / 步长是变量 / 循环变量在体内被改
gen "P1/varbound" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var s: i64 = 0;
    var i: i64 = 0;
    var n: i64 = 20;
    while (i < n) { s = s + 3; i += 1; }
    io.print_int(s);
    io.newline();
    io.print_int(i);
    io.newline();
    return 0;
}
Z
gen "P1/step2" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var s: i64 = 0;
    var i: i64 = 0;
    while (i < 20) { s = s + i; i += 2; }
    io.print_int(s);
    io.newline();
    io.print_int(i);
    io.newline();
    return 0;
}
Z
gen "P1/stepvar" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var s: i64 = 0;
    var i: i64 = 0;
    var k: i64 = 3;
    while (i < 100) { s = s + i; i += k; }
    io.print_int(s);
    io.newline();
    io.print_int(i);
    io.newline();
    return 0;
}
Z
gen "P1/modloopvar" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var s: i64 = 0;
    var i: i64 = 0;
    while (i < 100) { s = s + i; i = i + 3; }
    io.print_int(s);
    io.newline();
    io.print_int(i);
    io.newline();
    return 0;
}
Z
# 6 个提升变量（超出 RX_MAX_VARS = 5 的预算）
gen "P1/6vars" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var a: i64 = 1;
    var b: i64 = 2;
    var c: i64 = 3;
    var d: i64 = 4;
    var e: i64 = 5;
    var f: i64 = 6;
    var i: i64 = 0;
    while (i < 10) {
        a = a + 1;
        b = b + 2;
        c = c + 3;
        d = d + 4;
        e = e + 5;
        f = f + 6;
        i += 1;
    }
    io.print_int(a + b + c + d + e + f);
    io.newline();
    return 0;
}
Z
# 18 条语句（超出 RX_MAX_STMTS = 16）
gen "P1/many-stmts" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var s: i64 = 0;
    var i: i64 = 0;
    while (i < 10) {
        s = s + 1;
        s = s + 1;
        s = s + 1;
        s = s + 1;
        s = s + 1;
        s = s + 1;
        s = s + 1;
        s = s + 1;
        s = s + 1;
        s = s + 1;
        s = s + 1;
        s = s + 1;
        s = s + 1;
        s = s + 1;
        s = s + 1;
        s = s + 1;
        s = s + 1;
        s = s + 1;
        i += 1;
    }
    io.print_int(s);
    io.newline();
    return 0;
}
Z

# ---------------------------------------------------------------- P2：判据攻击
gen "P2/body-call" <<'Z'
module main;
import std.io;
fn bump() -> i64 {
    return 2;
}
fn main() -> i32 {
    var s: i64 = 0;
    var i: i64 = 0;
    while (i < 20) { s = s + bump(); i += 1; }
    io.print_int(s);
    io.newline();
    io.print_int(i);
    io.newline();
    return 0;
}
Z
gen "P2/body-call-arg" <<'Z'
module main;
import std.io;
fn id(x: i64) -> i64 {
    return x;
}
fn main() -> i32 {
    var s: i64 = 0;
    var i: i64 = 0;
    while (i < 20) { s = s + id(i); i += 1; }
    io.print_int(s);
    io.newline();
    io.print_int(i);
    io.newline();
    return 0;
}
Z
gen "P2/body-break" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var s: i64 = 0;
    var i: i64 = 0;
    while (i < 100) {
        if (i == 7) { break; }
        s = s + i;
        i += 1;
    }
    io.print_int(s);
    io.newline();
    io.print_int(i);
    io.newline();
    return 0;
}
Z
gen "P2/body-continue" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var s: i64 = 0;
    var i: i64 = 0;
    while (i < 20) {
        i += 1;
        if (i % 2 == 0) { continue; }
        s = s + i;
    }
    io.print_int(s);
    io.newline();
    io.print_int(i);
    io.newline();
    return 0;
}
Z
gen "P2/body-return" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var s: i64 = 0;
    var i: i64 = 0;
    while (i < 100) {
        s = s + i;
        if (i == 9) { return 7; }
        i += 1;
    }
    io.print_int(s);
    io.newline();
    return 0;
}
Z
gen "P2/array-write" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var a: [8]i64 = [8]i64{0, 1, 2, 3, 4, 5, 6, 7};
    var s: i64 = 0;
    var i: i64 = 0;
    while (i < 8) {
        s = s + a[i as usize];
        a[i as usize] = a[i as usize] + 1;
        i += 1;
    }
    io.print_int(s);
    io.newline();
    io.print_int(a[0] + a[7]);
    io.newline();
    return 0;
}
Z
gen "P2/struct-field" <<'Z'
module main;
import std.io;
struct B {
    x: i64,
    y: i64,
}
fn main() -> i32 {
    var b: B = B{ x: 0, y: 0 };
    var i: i64 = 0;
    while (i < 10) {
        b.x = b.x + 2;
        b.y = b.y + i;
        i += 1;
    }
    io.print_int(b.x);
    io.newline();
    io.print_int(b.y);
    io.newline();
    return 0;
}
Z
gen "P2/nested-while" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var t: i64 = 0;
    var r: i64 = 0;
    while (r < 3) {
        var s: i64 = 0;
        var j: i64 = 0;
        while (j < 10) { s = s + j; j += 1; }
        t = t + s;
        r += 1;
    }
    io.print_int(t);
    io.newline();
    return 0;
}
Z
gen "P2/two-loops" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var s: i64 = 0;
    var i: i64 = 0;
    while (i < 10) { s = s + i; i += 1; }
    var t: i64 = 0;
    var j: i64 = 10;
    while (j > 0) { t = t + j; j -= 1; }
    io.print_int(s);
    io.newline();
    io.print_int(t);
    io.newline();
    return 0;
}
Z
gen "P2/invariant-in-cond" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var s: i64 = 0;
    var i: i64 = 0;
    var n: i64 = 10;
    while (i < n) { s = s + n; i += 1; }
    io.print_int(s);
    io.newline();
    return 0;
}
Z
gen "P2/guard-if" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var s: i64 = 0;
    var i: i64 = 0;
    while (i < 100) {
        if (i < 50) { s = s + 1; }
        i += 1;
    }
    io.print_int(s);
    io.newline();
    return 0;
}
Z
gen "P2/guard-elif" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var s: i64 = 0;
    var i: i64 = 0;
    while (i < 100) {
        if (i < 30) { s = s + 1; } else if (i < 60) { s = s + 2; }
        i += 1;
    }
    io.print_int(s);
    io.newline();
    return 0;
}
Z
# 守卫里的累加 + 循环外把同一个变量按**别的路径**读
gen "P2/name-reuse-after" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var s: i64 = 0;
    var i: i64 = 0;
    while (i < 10) { s = s + 1; i += 1; }
    var s2: i64 = s * 2;
    io.print_int(s);
    io.newline();
    io.print_int(s2);
    io.newline();
    return 0;
}
Z

# ---------------------------------------------------------------- P3：宽度与溢出边界
for ty in i64 i32 u32 u64 usize; do
    case $ty in
    i64) mx=9223372036854775807; mn="0 - 9223372036854775807 - 1"; mxm=9223372036854775805 ;;
    i32) mx=2147483647; mn="0 - 2147483647 - 1"; mxm=2147483645 ;;
    u32) mx=4294967295; mn=0; mxm=4294967293 ;;
    u64) mx=18446744073709551615; mn=0; mxm=18446744073709551613 ;;
    usize) mx=18446744073709551615; mn=0; mxm=18446744073709551613 ;;
    esac
    case $ty in
    i64) c="" ;;
    *) c=" as i64" ;;
    esac
    # 累加器从 MAX 起：立即溢出（期望两侧都陷阱）
    gen "P3/$ty/max-plus1" <<Z
module main;
import std.io;
fn main() -> i32 {
    var s: $ty = $mx;
    var i: $ty = 0;
    while (i < 2) { s = s + 1; i += 1; }
    io.print_int(s$c);
    io.newline();
    return 0;
}
Z
    # 累加器从 MAX-2 起：刚好不溢出
    gen "P3/$ty/max-minus2" <<Z
module main;
import std.io;
fn main() -> i32 {
    var s: $ty = $mxm;
    var i: $ty = 0;
    while (i < 2) { s = s + 1; i += 1; }
    io.print_int(s$c);
    io.newline();
    return 0;
}
Z
    # 从 MIN 起做减法
    gen "P3/$ty/min-sub1" <<Z
module main;
import std.io;
fn main() -> i32 {
    var s: $ty = $mn;
    var i: $ty = 0;
    while (i < 2) { s = s - 1; i += 1; }
    io.print_int(s$c);
    io.newline();
    return 0;
}
Z
    # 乘法溢出（s * 2）—— 初值必须**装得进声明宽度**，否则参考前端直接 E0202 拒绝
    case $ty in
    i32) m0=1000000000 ;;
    u32) m0=1000000000 ;;
    *) m0=1099511627776 ;;
    esac
    gen "P3/$ty/mul-ovf" <<Z
module main;
import std.io;
fn main() -> i32 {
    var s: $ty = $m0;
    var i: $ty = 0;
    while (i < 40) { s = s * 2; i += 1; }
    io.print_int(s$c);
    io.newline();
    return 0;
}
Z
done

# 未参与提升的窄类型（i8 / i16 / u8 / u16）
for ty in i8 i16 u8 u16; do
    case $ty in
    i8) mx=127 ;;
    i16) mx=32767 ;;
    u8) mx=255 ;;
    u16) mx=65535 ;;
    esac
    gen "P3/$ty/add-ovf" <<Z
module main;
import std.io;
fn main() -> i32 {
    var s: $ty = $mx;
    var i: i64 = 0;
    while (i < 2) {
        s = s + 1;
        i += 1;
    }
    io.print_int(s as i64);
    io.newline();
    return 0;
}
Z
    gen "P3/$ty/mul-ovf" <<Z
module main;
import std.io;
fn main() -> i32 {
    var s: $ty = 100;
    var i: i64 = 0;
    while (i < 4) {
        s = s * 3;
        i += 1;
    }
    io.print_int(s as i64);
    io.newline();
    return 0;
}
Z
done

# 计数器免检（RX_NOCK）的攻击：体内另有语句把计数器抬过上界
gen "P3/nock-u32-raise" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var i: u32 = 0;
    var s: u32 = 0;
    while (i < 100) {
        i = i + 4294967295;
        i += 1;
        s = s + 1;
    }
    io.print_int(s as i64);
    io.newline();
    io.print_int(i as i64);
    io.newline();
    return 0;
}
Z
gen "P3/nock-i32-raise" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var i: i32 = 0;
    var s: i32 = 0;
    while (i < 100) {
        i = i + 2147483647;
        i += 1;
        s = s + 1;
    }
    io.print_int(s as i64);
    io.newline();
    return 0;
}
Z
gen "P3/nock-i64-raise" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var i: i64 = 0;
    var s: i64 = 0;
    while (i < 100) {
        i = i + 9223372036854775807;
        i += 1;
        s = s + 1;
    }
    io.print_int(s);
    io.newline();
    return 0;
}
Z
# 免检的**正常**面：i < N 且 i += 1，累加器在 i32 上到 MAX 附近
gen "P3/nock-i32-normal" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var i: i32 = 2147483640;
    var s: i32 = 0;
    while (i < 2147483647) {
        s = s + 1;
        i += 1;
    }
    io.print_int(s as i64);
    io.newline();
    io.print_int(i as i64);
    io.newline();
    return 0;
}
Z
gen "P3/nock-u32-normal" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var i: u32 = 4294967290;
    var s: u32 = 0;
    while (i < 4294967295) {
        s = s + 1;
        i += 1;
    }
    io.print_int(s as i64);
    io.newline();
    io.print_int(i as i64);
    io.newline();
    return 0;
}
Z
# 计数器是**另一个**变量：i 被写、j 被免检判定（形状不成立时必须不误判）
gen "P3/nock-other-var" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var i: u32 = 0;
    var j: u32 = 4294967295;
    var s: u32 = 0;
    while (i < 100) {
        j = j + 0;
        i += 1;
        s = s + 1;
    }
    io.print_int(s as i64);
    io.newline();
    io.print_int(j as i64);
    io.newline();
    return 0;
}
Z

# 混合宽度：累加器宽、计数器窄（必须与参考同解）
gen "P3/mixed-i64acc" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var s: i64 = 0;
    var i: i32 = 0;
    while (i < 100) { s = s + (i as i64); i += 1; }
    io.print_int(s);
    io.newline();
    return 0;
}
Z
gen "P3/mixed-i32acc" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var s: i32 = 0;
    var i: i64 = 0;
    while (i < 100) { s = s + (i as i32); i += 1; }
    io.print_int(s as i64);
    io.newline();
    return 0;
}
Z

# ---------------------------------------------------------------- P4：常量除数强度削减
for d in 1 2 3 4 5 7 8 16 31 32 33 63 64 65 127 128 129 255 256 257 1023 1024 1025 65535 65536 65537 1073741824 2147483646 2147483647; do
    for xv in 9223372036854775807 "0 - 9223372036854775807 - 1" -1234567; do
        gen "P4/i64/d$d/x$(printf '%s' "$xv" | tr -d ' -')" <<Z
module main;
import std.io;
fn main() -> i32 {
    var x: i64 = $xv;
    io.print_int(x / $d);
    io.newline();
    io.print_int(x % $d);
    io.newline();
    return 0;
}
Z
    done
done
for d in 1 2 3 7 8 127 128 129 65536 65537 2147483647; do
    for xv in 2147483647 "0 - 2147483647 - 1" -1234567; do
        gen "P4/i32/d$d/x$(printf '%s' "$xv" | tr -d ' -')" <<Z
module main;
import std.io;
fn main() -> i32 {
    var x: i32 = $xv;
    io.print_int((x / $d) as i64);
    io.newline();
    io.print_int((x % $d) as i64);
    io.newline();
    return 0;
}
Z
    done
done
# 无符号 2 的幂快路径（shr / and）
for d in 2 4 8 64 128 129 256 1024; do
    gen "P4/u32/d$d" <<Z
module main;
import std.io;
fn main() -> i32 {
    var x: u32 = 4294967295;
    io.print_int((x / $d) as i64);
    io.newline();
    io.print_int((x % $d) as i64);
    io.newline();
    return 0;
}
Z
    gen "P4/u64/d$d" <<Z
module main;
import std.io;
fn main() -> i32 {
    var x: u64 = 18446744073709551615;
    io.print_int((x / $d) as i64);
    io.newline();
    io.print_int((x % $d) as i64);
    io.newline();
    return 0;
}
Z
    gen "P4/usize/d$d" <<Z
module main;
import std.io;
fn main() -> i32 {
    var x: usize = 18446744073709551615;
    io.print_int((x / $d) as i64);
    io.newline();
    io.print_int((x % $d) as i64);
    io.newline();
    return 0;
}
Z
done
# 复合赋值 `/=` `%=`（含"除数不是整个右值"的边界）
for d in 1 2 3 7 8 127 128 2147483647; do
    gen "P4/asg/d$d" <<Z
module main;
import std.io;
fn main() -> i32 {
    var x: i64 = 9223372036854775807;
    x /= $d;
    io.print_int(x);
    io.newline();
    var y: i64 = 9223372036854775807;
    y %= $d;
    io.print_int(y);
    io.newline();
    return 0;
}
Z
done
gen "P4/asg/div-by-7*2" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var x: i64 = 9223372036854775807;
    x /= 7 * 2;
    io.print_int(x);
    io.newline();
    return 0;
}
Z
gen "P4/asg/div-by-7+2" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var x: i64 = 9223372036854775807;
    x /= 7 + 2;
    io.print_int(x);
    io.newline();
    return 0;
}
Z
gen "P4/asg/mod-by-7*2" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var x: i64 = 9223372036854775807;
    x %= 7 * 2;
    io.print_int(x);
    io.newline();
    return 0;
}
Z
gen "P4/asg/div-by-2*7" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var x: i64 = 9223372036854775807;
    x /= 2 * 7;
    io.print_int(x);
    io.newline();
    return 0;
}
Z
gen "P4/asg/mod-by-3+4" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var x: i64 = 9223372036854775807;
    x %= 3 + 4;
    io.print_int(x);
    io.newline();
    return 0;
}
Z
# 表达式边界（字面量后面还有运算符）
gen "P4/expr/div7-mul2" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var x: i64 = 9223372036854775807;
    io.print_int(x / 7 * 2);
    io.newline();
    return 0;
}
Z
gen "P4/expr/div7-add1" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var x: i64 = 9223372036854775807;
    io.print_int(x / 7 + 1);
    io.newline();
    return 0;
}
Z
gen "P4/expr/2x-div7" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var x: i64 = 123456789;
    io.print_int(2 * x / 7);
    io.newline();
    return 0;
}
Z
gen "P4/expr/paren-mod3" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var x: i64 = 9223372036854775807;
    io.print_int((x / 7) % 3);
    io.newline();
    return 0;
}
Z
gen "P4/expr/mod7-mul7" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var x: i64 = 9223372036854775807;
    io.print_int(x % 7 * 7);
    io.newline();
    return 0;
}
Z
gen "P4/expr/div7-sub2" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var x: i64 = 0 - 9223372036854775807 - 1;
    io.print_int(x / 7 - 2);
    io.newline();
    return 0;
}
Z
gen "P4/expr/neg1" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var x: i64 = 12;
    io.print_int(x / -1);
    io.newline();
    io.print_int(x % -1);
    io.newline();
    return 0;
}
Z
gen "P4/expr/neg7" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var x: i64 = 0 - 123456789;
    io.print_int(x / -7);
    io.newline();
    io.print_int(x % -7);
    io.newline();
    return 0;
}
Z
gen "P4/expr/div0" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var x: i64 = 12;
    io.print_int(x / 0);
    io.newline();
    return 0;
}
Z
gen "P4/expr/mod0" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var x: i64 = 12;
    io.print_int(x % 0);
    io.newline();
    return 0;
}
Z
gen "P4/expr/min-div-neg1" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var x: i64 = 0 - 9223372036854775807 - 1;
    io.print_int(x / -1);
    io.newline();
    return 0;
}
Z
gen "P4/expr/var-div" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var x: i64 = 9223372036854775807;
    var d: i64 = 7;
    io.print_int(x / d);
    io.newline();
    io.print_int(x % d);
    io.newline();
    return 0;
}
Z
gen "P4/expr/paren-divisor" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var x: i64 = 9223372036854775807;
    io.print_int(x / (7));
    io.newline();
    io.print_int(x % (7));
    io.newline();
    return 0;
}
Z
# 除数削减在**提升循环**里（常量除数 + 寄存器提升叠加）
gen "P4/loop/div7" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var s: i64 = 0;
    var i: i64 = 0;
    while (i < 1000) { s = s + i / 7; i += 1; }
    io.print_int(s);
    io.newline();
    return 0;
}
Z
gen "P4/loop/mod64-u" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var s: usize = 0;
    var i: usize = 0;
    while (i < 1000) { s = s + i % 64; i += 1; }
    io.print_int(s as i64);
    io.newline();
    return 0;
}
Z
gen "P4/loop/div-2^k-21" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var s: i64 = 0;
    var i: i64 = 0;
    while (i < 1000) { s = s + i / 129; i += 1; s = s + i % 127; }
    io.print_int(s);
    io.newline();
    return 0;
}
Z

# ---------------------------------------------------------------- P5：试探内联
gen "P5/add2-loop" <<'Z'
module main;
import std.io;
fn add2(x: i64, y: i64) -> i64 {
    return x + y;
}
fn main() -> i32 {
    var t: i64 = 0;
    var i: i64 = 0;
    while (i < 1000) { t = add2(t, i); i += 1; }
    io.print_int(t);
    io.newline();
    return 0;
}
Z
gen "P5/sq-loop" <<'Z'
module main;
import std.io;
fn sq(x: i64) -> i64 {
    return x * x;
}
fn main() -> i32 {
    var t: i64 = 0;
    var i: i64 = 0;
    while (i < 1000) { t = add(t, sq(i)); i += 1; }
    io.print_int(t);
    io.newline();
    return 0;
}
fn add(a: i64, b: i64) -> i64 {
    return a + b;
}
Z
for ty in i32 u32 i8 i16 u16 i64; do
    case $ty in
    i32) mx=2147483647 ;;
    u32) mx=4294967295 ;;
    i8) mx=127 ;;
    i16) mx=32767 ;;
    u16) mx=65535 ;;
    i64) mx=9223372036854775807 ;;
    esac
    gen "P5/param-$ty/overflow" <<Z
module main;
import std.io;
fn inc(x: $ty) -> $ty {
    return x + 1;
}
fn main() -> i32 {
    io.print_int((inc($mx as $ty)) as i64);
    io.newline();
    return 0;
}
Z
    gen "P5/param-$ty/ok" <<Z
module main;
import std.io;
fn inc(x: $ty) -> $ty {
    return x + 1;
}
fn main() -> i32 {
    io.print_int((inc(41 as $ty)) as i64);
    io.newline();
    return 0;
}
Z
done
# 不放行的形参宽度：u64 / usize / u8 / f64
gen "P5/param-u64" <<'Z'
module main;
import std.io;
fn inc(x: u64) -> u64 {
    return x + 1;
}
fn main() -> i32 {
    io.print_int((inc(18446744073709551614)) as i64);
    io.newline();
    return 0;
}
Z
gen "P5/param-usize" <<'Z'
module main;
import std.io;
fn inc(x: usize) -> usize {
    return x + 1;
}
fn main() -> i32 {
    io.print_int((inc(41)) as i64);
    io.newline();
    return 0;
}
Z
gen "P5/param-u8" <<'Z'
module main;
import std.io;
fn inc(x: u8) -> u8 {
    return x + 1;
}
fn main() -> i32 {
    io.print_int((inc(41 as u8)) as i64);
    io.newline();
    return 0;
}
Z
gen "P5/param-f64" <<'Z'
module main;
import std.io;
fn half(x: f64) -> f64 {
    return x / 2.0;
}
fn main() -> i32 {
    io.print_float(half(3.0));
    io.newline();
    return 0;
}
Z
# 可失败函数（`!T`）不内联
gen "P5/fallible" <<'Z'
module main;
import std.io;
fn div2(x: i64) -> !i64 {
    return x / 2;
}
fn main() -> i32 {
    let a = div2(8) catch |e| 0;
    io.print_int(a);
    io.newline();
    return 0;
}
Z
# 结构体返回不内联
gen "P5/struct-return" <<'Z'
module main;
import std.io;
struct P {
    x: i64,
    y: i64,
}
fn mk(a: i64) -> P {
    return P{ x: a, y: a + 1 };
}
fn main() -> i32 {
    let p = mk(5);
    io.print_int(p.x + p.y);
    io.newline();
    return 0;
}
Z
# 参数个数：0 / 3
gen "P5/zero-arg" <<'Z'
module main;
import std.io;
fn zero() -> i64 {
    return 7;
}
fn main() -> i32 {
    io.print_int(zero());
    io.newline();
    return 0;
}
Z
gen "P5/three-arg" <<'Z'
module main;
import std.io;
fn sum3(a: i64, b: i64, c: i64) -> i64 {
    return a + b + c;
}
fn main() -> i32 {
    io.print_int(sum3(1, 2, 3));
    io.newline();
    return 0;
}
Z
# 体内不是"只有一条 return <expr>"：语句 / 调用 / if
gen "P5/body-stmts" <<'Z'
module main;
import std.io;
fn f(x: i64) -> i64 {
    var t: i64 = x + 1;
    return t * 2;
}
fn main() -> i32 {
    io.print_int(f(5));
    io.newline();
    return 0;
}
Z
gen "P5/body-if" <<'Z'
module main;
import std.io;
fn g(x: i64) -> i64 {
    if (x < 0) { return 0 - x; }
    return x;
}
fn main() -> i32 {
    io.print_int(g(0 - 5));
    io.newline();
    io.print_int(g(5));
    io.newline();
    return 0;
}
Z
gen "P5/body-call" <<'Z'
module main;
import std.io;
fn inner(x: i64) -> i64 {
    return x + 1;
}
fn outer(x: i64) -> i64 {
    return inner(x) * 2;
}
fn main() -> i32 {
    io.print_int(outer(5));
    io.newline();
    return 0;
}
Z
# 递归（带基线条件 ⇒ 不是内联候选；调用必须仍然正确）
gen "P5/recursion" <<'Z'
module main;
import std.io;
fn fact(n: i64) -> i64 {
    if (n <= 1) { return 1; }
    return n * fact(n - 1);
}
fn main() -> i32 {
    io.print_int(fact(10));
    io.newline();
    return 0;
}
Z
# 表达式边界：内联结果后面还有运算符
gen "P5/expr-mul2" <<'Z'
module main;
import std.io;
fn one(x: i64) -> i64 {
    return x + 1;
}
fn main() -> i32 {
    var t: i64 = 3;
    io.print_int(one(t) * 2);
    io.newline();
    return 0;
}
Z
gen "P5/expr-2mul" <<'Z'
module main;
import std.io;
fn one(x: i64) -> i64 {
    return x + 1;
}
fn main() -> i32 {
    var t: i64 = 3;
    io.print_int(2 * one(t));
    io.newline();
    return 0;
}
Z
gen "P5/expr-div7" <<'Z'
module main;
import std.io;
fn one(x: i64) -> i64 {
    return x + 1;
}
fn main() -> i32 {
    var t: i64 = 100;
    io.print_int(one(t) / 7);
    io.newline();
    return 0;
}
Z
gen "P5/expr-mod3" <<'Z'
module main;
import std.io;
fn one(x: i64) -> i64 {
    return x + 1;
}
fn main() -> i32 {
    var t: i64 = 100;
    io.print_int(one(t) % 3);
    io.newline();
    return 0;
}
Z
gen "P5/expr-nested" <<'Z'
module main;
import std.io;
fn add2(x: i64, y: i64) -> i64 {
    return x + y;
}
fn main() -> i32 {
    io.print_int(add2(add2(1, 2), 3));
    io.newline();
    return 0;
}
Z
gen "P5/expr-arith-arg" <<'Z'
module main;
import std.io;
fn add2(x: i64, y: i64) -> i64 {
    return x + y;
}
fn main() -> i32 {
    var i: i64 = 4;
    io.print_int(add2(i * 2, i + 1));
    io.newline();
    return 0;
}
Z
gen "P5/expr-cmp" <<'Z'
module main;
import std.io;
fn add2(x: i64, y: i64) -> i64 {
    return x + y;
}
fn main() -> i32 {
    var i: i64 = 4;
    if (add2(i, 1) > 2 * i) {
        io.print_int(1);
    } else {
        io.print_int(0);
    }
    io.newline();
    return 0;
}
Z

# ---------------------------------------------------------------- P6：小 pass
# `<=` 上界的闭式求和
for m in 0 1 99 100 999 1000; do
    gen "P6/le/m$m" <<Z
module main;
import std.io;
fn main() -> i32 {
    var s: i64 = 0;
    var i: i64 = 0;
    while (i <= $m) { s = s + i; i += 1; }
    io.print_int(s);
    io.newline();
    io.print_int(i);
    io.newline();
    return 0;
}
Z
done
gen "P6/le/neg-start" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var s: i64 = 0;
    var i: i64 = 0 - 50;
    while (i <= 49) { s = s + i; i += 1; }
    io.print_int(s);
    io.newline();
    io.print_int(i);
    io.newline();
    return 0;
}
Z
gen "P6/le/i32-max" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var s: i32 = 0;
    var i: i32 = 2147483640;
    while (i <= 2147483647) { s = s + (i as i32); i += 1; }
    io.print_int(s as i64);
    io.newline();
    return 0;
}
Z
gen "P6/le/u32" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var s: u32 = 0;
    var i: u32 = 0;
    while (i <= 99) { s = s + i; i += 1; }
    io.print_int(s as i64);
    io.newline();
    io.print_int(i as i64);
    io.newline();
    return 0;
}
Z
# 计数器免检：正常面
gen "P6/nock/basic" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var s: i64 = 0;
    var i: i64 = 0;
    while (i < 1000) { s = s + i; i += 1; }
    io.print_int(s);
    io.newline();
    return 0;
}
Z
gen "P6/nock/three-stmt" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var s: i64 = 0;
    var i: i64 = 0;
    var t: i64 = 0;
    while (i < 1000) { s = s + i; t = t + 1; i += 1; }
    io.print_int(s);
    io.newline();
    io.print_int(t);
    io.newline();
    return 0;
}
Z
gen "P6/nock/le-cond" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var s: i64 = 0;
    var i: i64 = 0;
    while (i <= 999) { s = s + 2; i += 1; }
    io.print_int(s);
    io.newline();
    return 0;
}
Z
gen "P6/nock/guard" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var s: i64 = 0;
    var i: i64 = 0;
    while (i < 1000) {
        if (i < 500) { s = s + 1; }
        i += 1;
    }
    io.print_int(s);
    io.newline();
    return 0;
}
Z
# `@len` 作上界（栈上长度 / 定长数组）
gen "P6/len/while-array" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var xs: [6]i64 = [6]i64{1, 2, 3, 4, 5, 6};
    var s: i64 = 0;
    var i: usize = 0;
    while (i < @len(xs)) { s = s + xs[i]; i += 1; }
    io.print_int(s);
    io.newline();
    io.print_int(i as i64);
    io.newline();
    return 0;
}
Z
gen "P6/len/for-array" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var xs: [6]i64 = [6]i64{1, 2, 3, 4, 5, 6};
    var s: i64 = 0;
    for v in xs { s = s + v; }
    io.print_int(s);
    io.newline();
    return 0;
}
Z
gen "P6/len/for-slice-expr" <<'Z'
module main;
import std.io;
fn sum(xs: []i64) -> i64 {
    var s: i64 = 0;
    for v in xs { s = s + v; }
    return s;
}
fn main() -> i32 {
    var xs: [5]i64 = [5]i64{1, 2, 3, 4, 5};
    io.print_int(sum(xs[0..]));
    io.newline();
    return 0;
}
Z
gen "P6/len/while-len-modify" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var xs: [5]i64 = [5]i64{0, 0, 0, 0, 0};
    var s: i64 = 0;
    var i: usize = 0;
    while (i < @len(xs)) {
        xs[i] = xs[i] + 1;
        s = s + xs[i];
        i += 1;
    }
    io.print_int(s);
    io.newline();
    io.print_int(@len(xs) as i64);
    io.newline();
    return 0;
}
Z
gen "P6/len/str-len" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    let t = "hello world";
    io.print_int(@len(t) as i64);
    io.newline();
    var s: i64 = 0;
    var i: usize = 0;
    while (i < @len(t)) { s = s + 1; i += 1; }
    io.print_int(s);
    io.newline();
    return 0;
}
Z

# ---------------------------------------------------------------- P7：复合赋值的除法（本轮新增的攻击面）
# 宽无符号目标的 `/= %=`（改动前用**有符号** idiv：`g %= 10` 得 -1、`g /= 3` 得 0）
for ty in u32 u64 usize; do
    case $ty in
    u32) mx=4294967295 ;;
    *) mx=18446744073709551615 ;;
    esac
    gen "P7/asg-$ty/div3" <<Z
module main;
import std.io;
fn main() -> i32 {
    var x: $ty = $mx;
    x /= 3;
    io.print_int(x as i64);
    io.newline();
    return 0;
}
Z
    gen "P7/asg-$ty/mod7" <<Z
module main;
import std.io;
fn main() -> i32 {
    var x: $ty = $mx;
    x %= 7;
    io.print_int(x as i64);
    io.newline();
    return 0;
}
Z
    gen "P7/asg-$ty/divvar" <<Z
module main;
import std.io;
fn main() -> i32 {
    var x: $ty = $mx;
    var d: $ty = 3;
    x /= d;
    io.print_int(x as i64);
    io.newline();
    var y: $ty = $mx;
    y %= d;
    io.print_int(y as i64);
    io.newline();
    return 0;
}
Z
    gen "P7/asg-$ty/divpow2" <<Z
module main;
import std.io;
fn main() -> i32 {
    var x: $ty = $mx;
    x /= 2;
    io.print_int(x as i64);
    io.newline();
    return 0;
}
Z
done
# 有符号目标的负数 / 零除数（复合赋值）
gen "P7/asg-i64/div-neg7" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var x: i64 = 0 - 123456789;
    x /= -7;
    io.print_int(x);
    io.newline();
    var y: i64 = 0 - 123456789;
    y %= -7;
    io.print_int(y);
    io.newline();
    return 0;
}
Z
gen "P7/asg-i64/div-zero" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var x: i64 = 12;
    x /= 0;
    io.print_int(x);
    io.newline();
    return 0;
}
Z
gen "P7/asg-i64/mod-zero" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var x: i64 = 12;
    x %= 0;
    io.print_int(x);
    io.newline();
    return 0;
}
Z
gen "P7/asg-i64/div-zero-var" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var x: i64 = 12;
    var d: i64 = 0;
    x /= d;
    io.print_int(x);
    io.newline();
    return 0;
}
Z
gen "P7/asg-i64/mod-zero-var" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var x: i64 = 12;
    var d: i64 = 0;
    x %= d;
    io.print_int(x);
    io.newline();
    return 0;
}
Z
gen "P7/asg-i64/min-div-neg1" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var x: i64 = 0 - 9223372036854775807 - 1;
    x /= -1;
    io.print_int(x);
    io.newline();
    return 0;
}
Z
gen "P7/asg-i64/min-mod-neg1" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var x: i64 = 0 - 9223372036854775807 - 1;
    x %= -1;
    io.print_int(x);
    io.newline();
    return 0;
}
Z
gen "P7/asg-i64/min-div-neg1-var" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var x: i64 = 0 - 9223372036854775807 - 1;
    var d: i64 = 0 - 1;
    x /= d;
    io.print_int(x);
    io.newline();
    return 0;
}
Z
# 表达式路径的 `MIN % -1` / 变量除数 -1
gen "P7/expr/min-mod-neg1" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var x: i64 = 0 - 9223372036854775807 - 1;
    io.print_int(x % -1);
    io.newline();
    return 0;
}
Z
gen "P7/expr/min-div-var-neg1" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var x: i64 = 0 - 9223372036854775807 - 1;
    var d: i64 = 0 - 1;
    io.print_int(x / d);
    io.newline();
    return 0;
}
Z
gen "P7/expr/min-mod-var-neg1" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var x: i64 = 0 - 9223372036854775807 - 1;
    var d: i64 = 0 - 1;
    io.print_int(x % d);
    io.newline();
    return 0;
}
Z
gen "P7/expr/u64-div-var" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var x: u64 = 18446744073709551615;
    var d: u64 = 10;
    io.print_int((x / d) as i64);
    io.newline();
    io.print_int((x % d) as i64);
    io.newline();
    return 0;
}
Z
gen "P7/expr/u64-min-like" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var x: u64 = 9223372036854775808;
    io.print_int((x / 3) as i64);
    io.newline();
    io.print_int((x % 3) as i64);
    io.newline();
    return 0;
}
Z
# 提升循环里的复合赋值除法
gen "P7/loop/asg-div7" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var s: i64 = 1000000;
    var i: i64 = 0;
    while (i < 1000) {
        s /= 7;
        i += 1;
    }
    io.print_int(s);
    io.newline();
    return 0;
}
Z
gen "P7/loop/asg-mod7" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var s: u64 = 18446744073709551615;
    var i: u64 = 0;
    while (i < 100) {
        s %= 7;
        i += 1;
    }
    io.print_int(s as i64);
    io.newline();
    return 0;
}
Z

# ---------------------------------------------------------------- P8：免检判据的更多攻击形状
gen "P8/nock-raise-after" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var i: u32 = 0;
    var s: u32 = 0;
    while (i < 100) {
        i += 1;
        i = i + 4294967295;
        s = s + 1;
    }
    io.print_int(s as i64);
    io.newline();
    return 0;
}
Z
gen "P8/nock-raise-guarded" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var i: u32 = 0;
    var s: u32 = 0;
    while (i < 100) {
        if (i > 0) { i = i + 4294967295; }
        i += 1;
        s = s + 1;
    }
    io.print_int(s as i64);
    io.newline();
    return 0;
}
Z
gen "P8/nock-two-increments" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var i: i64 = 0;
    var s: i64 = 0;
    while (i < 100000) {
        i += 1;
        i += 1;
        s = s + 1;
    }
    io.print_int(s);
    io.newline();
    io.print_int(i);
    io.newline();
    return 0;
}
Z
gen "P8/nock-var-decl-only" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var i: u32 = 4294967290;
    var s: u32 = 0;
    while (i < 4294967295) {
        var t: u32 = 1;
        i += t;
        s = s + 1;
    }
    io.print_int(s as i64);
    io.newline();
    io.print_int(i as i64);
    io.newline();
    return 0;
}
Z
gen "P8/nock-i32-at-max" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var i: i32 = 2147483646;
    var s: i32 = 0;
    while (i < 2147483647) {
        s = s + 1;
        i += 1;
    }
    io.print_int(s as i64);
    io.newline();
    io.print_int(i as i64);
    io.newline();
    return 0;
}
Z
gen "P8/nock-i32-raise-then-exit" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var i: i32 = 0;
    var s: i32 = 0;
    while (i < 3) {
        i = i + 2147483647;
        i += 1;
        s = s + 1;
    }
    io.print_int(s as i64);
    io.newline();
    io.print_int(i as i64);
    io.newline();
    return 0;
}
Z
gen "P8/nock-u64-raise" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var i: u64 = 0;
    var s: u64 = 0;
    while (i < 3) {
        i = i + 18446744073709551615;
        i += 1;
        s = s + 1;
    }
    io.print_int(s as i64);
    io.newline();
    io.print_int(i as i64);
    io.newline();
    return 0;
}
Z
# 借还检查挡住的别名：写入被借用变量会被前端拒绝（我们与参考都拒绝 ⇒ 无对照样本，如实记账）
gen "P8/alias-borrow" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var s: i64 = 0;
    var p: *mut i64 = &mut s;
    unsafe { *p = 5; }
    io.print_int(s);
    io.newline();
    return 0;
}
Z

# ---------------------------------------------------------------- P9：更多形状（除数在体内 / 调用点实参 / 循环不变量被写）
gen "P9/loop/div-by-counter" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var s: i64 = 100;
    var i: i64 = 0;
    while (i < 5) {
        s = s / i;
        i += 1;
    }
    io.print_int(s);
    io.newline();
    return 0;
}
Z
gen "P9/loop/div-by-counter-plus1" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var s: i64 = 100;
    var i: i64 = 0;
    while (i < 5) {
        s = s / (i + 1);
        i += 1;
    }
    io.print_int(s);
    io.newline();
    return 0;
}
Z
gen "P9/loop/mod-by-counter-plus1" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var s: i64 = 0;
    var i: i64 = 1;
    while (i < 10) {
        s = s + 7 % i;
        i += 1;
    }
    io.print_int(s);
    io.newline();
    return 0;
}
Z
# 循环不变量在体内被改（上界本身变化）
gen "P9/loop/bound-changed" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var s: i64 = 0;
    var i: i64 = 0;
    var n: i64 = 10;
    while (i < n) {
        n = n - 1;
        s = s + 1;
        i += 1;
    }
    io.print_int(s);
    io.newline();
    io.print_int(i);
    io.newline();
    io.print_int(n);
    io.newline();
    return 0;
}
Z
gen "P9/loop/bound-touched" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var s: i64 = 0;
    var i: i64 = 0;
    var n: i64 = 10;
    while (i < n) {
        n = n + 0;
        s = s + 2;
        i += 1;
    }
    io.print_int(s);
    io.newline();
    return 0;
}
Z
# 数组元素实参与切片遍历（宽度 / 字节紧凑）
gen "P9/for-u8-array" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var xs: [4]u8 = [4]u8{1, 2, 3, 4};
    var s: i64 = 0;
    for v in xs { s = s + (v as i64); }
    io.print_int(s);
    io.newline();
    return 0;
}
Z
gen "P9/for-i32-array" <<'Z'
module main;
import std.io;
fn main() -> i32 {
    var xs: [5]i32 = [5]i32{10, 20, 30, 40, 50};
    var s: i64 = 0;
    for v in xs { s = s + (v as i64); }
    io.print_int(s);
    io.newline();
    return 0;
}
Z
gen "P9/for-slice-i32" <<'Z'
module main;
import std.io;
fn sum(xs: []i32) -> i64 {
    var s: i64 = 0;
    for v in xs { s = s + (v as i64); }
    return s;
}
fn main() -> i32 {
    var xs: [4]i32 = [4]i32{1, 2, 3, 4};
    io.print_int(sum(xs[0..]));
    io.newline();
    return 0;
}
Z
gen "P9/len-while-slice" <<'Z'
module main;
import std.io;
fn sum(xs: []i64) -> i64 {
    var s: i64 = 0;
    var i: usize = 0;
    while (i < @len(xs)) {
        s = s + xs[i];
        i += 1;
    }
    return s;
}
fn main() -> i32 {
    var xs: [4]i64 = [4]i64{7, 8, 9, 10};
    io.print_int(sum(xs[0..]));
    io.newline();
    return 0;
}
Z
# 内联：实参是数组元素 / 实参是调用 / 实参参与运算
gen "P9/inline/arg-elem" <<'Z'
module main;
import std.io;
fn sq(x: i64) -> i64 {
    return x * x;
}
fn main() -> i32 {
    var a: [3]i64 = [3]i64{2, 3, 4};
    var t: i64 = 0;
    t = t + sq(a[0]);
    t = t + sq(a[1 as usize]);
    io.print_int(t);
    io.newline();
    return 0;
}
Z
gen "P9/inline/arg-call" <<'Z'
module main;
import std.io;
fn sq(x: i64) -> i64 {
    return x * x;
}
fn inc(x: i64) -> i64 {
    return x + 1;
}
fn main() -> i32 {
    io.print_int(sq(inc(4)));
    io.newline();
    return 0;
}
Z
gen "P9/inline/two-calls-expr" <<'Z'
module main;
import std.io;
fn add2(x: i64, y: i64) -> i64 {
    return x + y;
}
fn main() -> i32 {
    var t: i64 = 5;
    io.print_int(add2(t, 1) + add2(t, 2));
    io.newline();
    return 0;
}
Z
gen "P9/inline/in-loop-guard" <<'Z'
module main;
import std.io;
fn add2(x: i64, y: i64) -> i64 {
    return x + y;
}
fn main() -> i32 {
    var t: i64 = 0;
    var i: i64 = 0;
    while (i < 10) {
        if (i < 5) { t = add2(t, 1); }
        i += 1;
    }
    io.print_int(t);
    io.newline();
    return 0;
}
Z
echo "--- 共 $n_all 条；开始双通道编译 ---"

# 阶段 1：参考通道（并行）
xargs -P "$JOBS" -I{} sh -c '"$1" build "$2" -o "$3" >"${3%.ref}.log" 2>&1; echo "$?" > "${3%.ref}.rc"' \
    _ "$Z" "$D/src/{}.z" "$D/ref/{}.ref" < "$D/ids.txt"
# 阶段 2：自举通道（并行；自举后端本身很快，但排版/链接仍走 zig cc 的只有参考侧）
Z_SELF_BACKEND="$SB" xargs -P "$JOBS" -I{} sh -c 'Z_SELF_BACKEND="$1" "$2" build --cc=self "$3" -o "$4" >"${4%.self}.slog" 2>&1; echo "$?" > "${4%.self}.src"' \
    _ "$SB" "$Z" "$D/src/{}.z" "$D/self/{}.self" < "$D/ids.txt"

# 阶段 3：跑 + 逐条判据
n_ok=0
n_wrong=0
n_ft=0
n_mt=0
n_to=0
n_bf=0
n_kn=0
n_raw=0
first_bad=""
while read -r id; do
    rrc=$(cat "$D/ref/$id.rc" 2>/dev/null || echo 9)
    if [ "$rrc" != 0 ]; then
        n_kn=$((n_kn + 1))
        printf '%-60s | REFREJECT（参考侧编不出来，无对照；不计入失败）\n' "${id#*-}"
        continue
    fi
    src=$(cat "$D/self/$id.src" 2>/dev/null || echo 9)
    if [ "$src" != 0 ]; then
        if grep -q "error\[E09" "$D/self/$id.slog" 2>/dev/null; then
            n_bf=$((n_bf + 1))
            printf '%-60s | SELFREFUSE: %s\n' "${id#*-}" \
                "$(grep -m1 'error\[E09' "$D/self/$id.slog" | cut -c1-96)"
        else
            n_raw=$((n_raw + 1))
            [ -z "$first_bad" ] && first_bad="$id (零诊断失败)"
            printf '%-60s | **REFUSED-RAW**（自举通道失败但没有具名诊断）\n' "${id#*-}"
        fi
        continue
    fi
    chmod +x "$D/ref/$id.ref" "$D/self/$id.self" 2>/dev/null
    ro=$(timeout "$TMO" "$D/ref/$id.ref" 2>&1)
    rr=$?
    so=$(timeout "$TMO" "$D/self/$id.self" 2>&1)
    sr=$?
    ro1=$(printf '%s' "$ro" | tr '\n' ' ')
    so1=$(printf '%s' "$so" | tr '\n' ' ')
    if [ "$rr" = "124" ] || [ "$sr" = "124" ]; then
        n_to=$((n_to + 1))
        v="TIMEOUT(ref=$rr self=$sr)"
    elif [ "$rr" = "0" ] && [ "$sr" != "0" ]; then
        n_ft=$((n_ft + 1))
        v="**FALSETRAP**"
    elif [ "$rr" != "0" ] && [ "$sr" = "0" ]; then
        n_mt=$((n_mt + 1))
        v="**MISSINGTRAP**"
    elif [ "$rr" != "$sr" ]; then
        n_wrong=$((n_wrong + 1))
        v="**WRONG(rc)**"
    elif [ "$ro" != "$so" ]; then
        n_wrong=$((n_wrong + 1))
        v="**WRONG**"
    else
        n_ok=$((n_ok + 1))
        v=OK
    fi
    case "$v" in
    OK*) ;;
    *) [ -z "$first_bad" ] && first_bad="$id" ;;
    esac
    printf '%-60s | ref %-3s %-24s | self %-3s %-24s | %s\n' \
        "${id#*-}" "$rr" "$(printf '%s' "$ro1" | cut -c1-24)" "$sr" "$(printf '%s' "$so1" | cut -c1-24)" "$v"
    rm -f "$D/ref/$id.ref" "$D/self/$id.self"
done < "$D/ids.txt"

echo
echo "== 合计：$n_all 条 =="
echo "   OK           $n_ok"
echo "   WRONG        $n_wrong"
echo "   FALSETRAP    $n_ft"
echo "   MISSINGTRAP  $n_mt"
echo "   TIMEOUT      $n_to"
echo "   SELFREFUSE   $n_bf（既有能力缺口，具名拒绝，不计入失败）"
echo "   REFUSED-RAW  $n_raw（零诊断失败 = 缺陷）"
echo "   REFREJECT    $n_kn（参考侧编不出来，无对照，不计入失败）"
[ -n "$first_bad" ] && echo "   首个异常：$first_bad"
if [ "$n_wrong" -eq 0 ] && [ "$n_ft" -eq 0 ] && [ "$n_mt" -eq 0 ] && [ "$n_raw" -eq 0 ]; then
    echo "RESULT: PASS（错值/假陷阱/漏陷阱/零诊断失败 = 0）"
    exit 0
fi
echo "RESULT: FAIL（有错值/假陷阱/漏陷阱/零诊断失败，见上表）"
exit 1
