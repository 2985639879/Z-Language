#!/bin/sh
# **窄整数宽度系统**对抗性探针矩阵（M3-290）。
#
# 目的：**找漏判**（静默错值 / 假陷阱 / 漏陷阱），不是加功能。矩阵**内联**在本文件里
# （自带全部探针源码，和 `tools/closedform_probe.sh` / `tools/opt_probe.sh` 一样是
# "一份脚本跑到底"）。目标面是 `std/selfexpr.z` 里与**整数宽度**相关的判据：
#   `fe_ty_code`（类型码）、`fe_operand_wcode`（操作数声明宽度）、`fe_operand_is_wide`
#   （无符号 64 位形态）、`cg_mid_wcheck`（中间点范围检查）、`cg_wcheck_*`（存点检查）、
#   `rx_wchk_reg`（提升路径的写回检查）、`rx_wclass`（提升宽度类别）、`fe_emit_cast`（`as`）、
#   `cg_div_ovf_guard`（`MIN / -1`）、`fe_shift`（移位上限与结果截断）、
#   `RX_NOCK`（计数器免检）、`RX_CF`（闭式归纳变量求和）。
#
# 维度（前缀就是分类，汇总按判定统计）：
#   W1  窄类型的**存储点**：8 种宽度 × 5 种复合赋值 × 上/下界入口（`+= -= *= /= %=`）
#   W2  窄类型的**中间表达式**（没有存储点，算完直接打印）：8 宽度 × 5 运算
#   W3  窄类型的**安全面**（不该陷阱的形状）：同 8 宽度 × 5 运算，值域内
#   W4  `as` 转换：窄↔宽、有符号↔无符号、`as` 链、`as` 后在条件/实参/返回值/运算里
#   W5  无符号语义：`u64`/`usize` 的 `< / %`，操作数是**裸符号**与**复合表达式**两种形态
#   W6  混合宽度：显式 `as` 的 i32/i64、u8/i32、u32/u64 组合（隐式混宽是 E0202，单列）
#   W7  边界值与**字面量恰好越界**（声明处即拒绝）
#   W8  移位：8 宽度 × 移位量（宽度内 / 恰好在位宽上）× 左/右移 × 存储/中间/比较
#   W9  条件与分支里的窄类型（比较、`if`、`while` 条件、负值）
#   W10 与优化器的交互：提升循环里的窄累加器、免检计数器（`<` 与 `<=` / `>` / `>=`）、
#      闭式变体用 i32/u32/i64/u64 累加器、体内声明窄变量
#   W11 参数 / 返回值 / 结构体字段 / 数组元素 / 切片 / 可选载荷 / 泛型实例
#   W12 `MIN / -1`、除零/取模零、一元负、位运算（各族在窄宽度上的语义）
#
# 每个探针都是**同一份 `.z`**：参考通道（`z build`，C99+zig cc）编一次、自举通道
# （`z build --cc=self`，机器码后端）编一次，跑，比 `rc + stdout + stderr`。
# **stdout 与 stderr 分开比**（不是 `2>&1`）：合并流里两条管道的缓冲顺序不确定，
# 会让"先打印再陷阱"的用例变成假差异。
#
# 用法：
#   sh tools/width_probe.sh                     # 默认 zig-out/bin/zself，超时 10s
#   sh tools/width_probe.sh /tmp/zself_old      # 指定另一份自举后端（做"改动前"对照）
#   PROBE_TMO=30 sh tools/width_probe.sh
#   PROBE_JOBS=8 sh tools/width_probe.sh        # 并行编译数（默认 nproc）
#
# 判定口径（每行最后一列）：
#   OK                    参考与自举 rc 相同、stdout 与 stderr 都逐字节相同
#   WRONG                 两边都正常结束、但输出不同（**静默错值**，必须为 0）
#   FALSETRAP             参考正常结束、我们陷阱（**误报**，必须为 0）
#   MISSINGTRAP           参考陷阱、我们正常结束（**漏掉陷阱**，必须为 0）
#   TIMEOUT               参考正常结束、我们超时（rc=124）：语义上"漏了陷阱后死循环"或
#                         真的不可观测，必须在报告里逐条论证
#   SELFREFUSE            参考编得出来、自举通道**具名拒绝**（E09xx）。既有能力缺口，
#                         单独记账、不计入失败（它不会产生错值）；**新增**的拒绝算回归。
#   REFUSED-RAW           自举通道编译失败但**没有具名诊断**（零诊断失败 = 缺陷）
#   REFREJECT             参考通道自己编不出来 —— 没有可比对象，只记账
#   REFREJECT-SELFACCEPT  参考前端拒绝、自举通道照收（`--cc=self` 的**历史契约**：
#                         它直接吃源码、有自己的可接受子集；参考侧诊断照样打印）。
#                         不是本轮的问题，单独记账、不计入失败。
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
Z="$ROOT/zig-out/bin/z"
SB=${1:-$ROOT/zig-out/bin/zself}
TMO=${PROBE_TMO:-10}
JOBS=${PROBE_JOBS:-$(nproc 2>/dev/null || echo 4)}
D="$ROOT/.tmp/widthprobe"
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

echo "== 窄整数宽度对抗性探针（self backend: $SB；超时 ${TMO}s；并行 $JOBS）=="
echo "--- 生成探针源码 ---"
# ======================= 以下就是内联的探针矩阵 =======================
# 每个 `gen NAME` 从 stdin 读一整份程序；NAME 前缀是维度（W1…W12 见文件头注释）。

# 每个宽度的**上界/下界/安全值**（下界一律写成 `0 - X` 的表达式，避免负字面量的
# 解析差异；无符号宽度的下界就是 0）。
for ty in i8 i16 i32 u8 u16 u32 i64 u64; do
    case $ty in
    i8) mx=127; mn='0 - 128'; smx=100; smn='0 - 100'; ok1=1 ;;
    i16) mx=32767; mn='0 - 32768'; smx=30000; smn='0 - 30000'; ok1=1 ;;
    i32) mx=2147483647; mn='0 - 2147483648'; smx=2000000000; smn='0 - 2000000000'; ok1=1 ;;
    u8) mx=255; mn=0; smx=200; smn=0; ok1=1 ;;
    u16) mx=65535; mn=0; smx=60000; smn=0; ok1=1 ;;
    u32) mx=4294967295; mn=0; smx=4000000000; smn=0; ok1=1 ;;
    i64) mx=9223372036854775807; mn='0 - 9223372036854775807 - 1'; smx=9000000000000000000; smn='0 - 9000000000000000000'; ok1=1 ;;
    u64) mx=18446744073709551615; mn=0; smx=18000000000000000000; smn=0; ok1=1 ;;
    esac

    # ------------------------------------------------- W1：存储点（复合赋值）
    for op in add sub mul div mod; do
        case $op in
        add) o='+='; v=1 ;;
        sub) o='-='; v=1 ;;
        mul) o='*='; v=2 ;;
        div) o='/='; v=0 ;;   # 除零：所有宽度都必陷阱（MIN/-1 见 W7）
        mod) o='%='; v=0 ;;   # 取模零：同上
        esac
        case $op in
        sub) st=$mn ;;   # 下界再减 1 ⇒ 该陷阱
        *) st=$mx ;;     # 上界再做加法/乘法/除法 ⇒ 该陷阱
        esac
        gen "W1/$ty/$op/trap" <<Z
module main;
import std.io;
fn main() -> !void {
    var a: $ty = $st;
    a $o $v;
    io.print_int(a as i64);
    io.newline();
}
Z
        gen "W1/$ty/$op/ok" <<Z
module main;
import std.io;
fn main() -> !void {
    var a: $ty = $ok1;
    a $o 1;
    io.print_int(a as i64);
    io.newline();
}
Z
    done

    # ------------------------------------------------- W2：中间表达式（无存储点）
    gen "W2/$ty/add-max" <<Z
module main;
import std.io;
fn main() -> !void {
    var a: $ty = $smx;
    var b: $ty = $smx;
    io.print_int((a + b) as i64);
    io.newline();
}
Z
    gen "W2/$ty/sub-min" <<Z
module main;
import std.io;
fn main() -> !void {
    var a: $ty = $smn;
    var b: $ty = $smx;
    io.print_int((a - b) as i64);
    io.newline();
}
Z
    gen "W2/$ty/mul-max" <<Z
module main;
import std.io;
fn main() -> !void {
    var a: $ty = $smx;
    var b: $ty = 2;
    io.print_int((a * b) as i64);
    io.newline();
}
Z
    gen "W2/$ty/add-ok" <<Z
module main;
import std.io;
fn main() -> !void {
    var a: $ty = $ok1;
    var b: $ty = $ok1;
    io.print_int((a + b) as i64);
    io.newline();
}
Z
    gen "W2/$ty/paren-max" <<Z
module main;
import std.io;
fn main() -> !void {
    var a: $ty = $smx;
    var b: $ty = $smx;
    io.print_int(((a) + (b)) as i64);
    io.newline();
}
Z
    gen "W2/$ty/lit-max" <<Z
module main;
import std.io;
fn main() -> !void {
    var a: $ty = $smx;
    io.print_int((a + $smx) as i64);
    io.newline();
}
Z
    # 中间表达式 + 再运算（复合形态的宽度传播）
    gen "W2/$ty/chain" <<Z
module main;
import std.io;
fn main() -> !void {
    var a: $ty = $smx;
    var b: $ty = $smx;
    io.print_int(((a + b) + a) as i64);
    io.newline();
}
Z
done

# ---------------------------------------------------------------- W3：安全面
for ty in i8 i16 i32 u8 u16 u32 i64 u64; do
    gen "W3/$ty/add" <<Z
module main;
import std.io;
fn main() -> !void {
    var a: $ty = 3;
    var b: $ty = 4;
    io.print_int((a + b) as i64);
    io.newline();
}
Z
    gen "W3/$ty/mul" <<Z
module main;
import std.io;
fn main() -> !void {
    var a: $ty = 3;
    var b: $ty = 4;
    io.print_int((a * b) as i64);
    io.newline();
}
Z
    gen "W3/$ty/neg" <<Z
module main;
import std.io;
fn main() -> !void {
    var a: $ty = 3;
    io.print_int((0 - a) as i64);
    io.newline();
}
Z
    gen "W3/$ty/div" <<Z
module main;
import std.io;
fn main() -> !void {
    var a: $ty = 100;
    var b: $ty = 7;
    io.print_int((a / b) as i64);
    io.newline();
    io.print_int((a % b) as i64);
    io.newline();
}
Z
    gen "W3/$ty/cmp" <<Z
module main;
import std.io;
fn main() -> !void {
    var a: $ty = 3;
    var b: $ty = 4;
    if (a < b) { io.print_int(1); } else { io.print_int(0); }
    io.newline();
}
Z
done

# ---------------------------------------------------------------- W4：`as` 转换
cast() {
    gen "W4/$1" <<Z
module main;
import std.io;
fn main() -> !void {
$2
}
Z
}
cast u64-to-i8 '    var a: u64 = 18446744073709551615;
    io.print_int((a as i8) as i64);
    io.newline();'
cast u64-to-u8 '    var a: u64 = 18446744073709551615;
    io.print_int((a as u8) as i64);
    io.newline();'
cast u64-to-i32 '    var a: u64 = 18446744073709551615;
    io.print_int((a as i32) as i64);
    io.newline();'
cast i64-to-u8 '    var a: i64 = 0 - 1;
    io.print_int((a as u8) as i64);
    io.newline();'
cast i64-to-i8 '    var a: i64 = 511;
    io.print_int((a as i8) as i64);
    io.newline();'
cast i8-to-u32 '    var a: i8 = 0 - 1;
    io.print_int((a as u32) as i64);
    io.newline();'
cast u8-to-i32 '    var a: u8 = 255;
    io.print_int((a as i32) as i64);
    io.newline();'
cast u8-to-i8 '    var a: u8 = 200;
    io.print_int((a as i8) as i64);
    io.newline();'
cast i16-to-u8 '    var a: i16 = 0 - 1;
    io.print_int((a as u8) as i64);
    io.newline();'
cast u16-to-i8 '    var a: u16 = 65535;
    io.print_int((a as i8) as i64);
    io.newline();'
cast i32-to-u8 '    var a: i32 = 0 - 1;
    io.print_int((a as u8) as i64);
    io.newline();'
cast chain-1 '    var a: i64 = 511;
    io.print_int((((a as u8) as i8) as i64) as i64);
    io.newline();'
cast chain-2 '    var a: u8 = 255;
    io.print_int(((a as i16) as u8) as i64);
    io.newline();'
cast chain-3 '    var a: i8 = 0 - 128;
    io.print_int(((a as i32) as i8) as i64);
    io.newline();'
cast as-then-add-narrow '    var a: i64 = 200;
    var b: i8 = a as i8;
    io.print_int((b + 0) as i64);
    io.newline();'
cast as-then-add-too-big '    var a: i64 = 200;
    var b: i8 = a as i8;
    io.print_int((b - 100) as i64);
    io.newline();'
cast as-in-cond '    var a: u64 = 18446744073709551615;
    if ((a as i64) < 0) { io.print_int(1); } else { io.print_int(0); }
    io.newline();'
cast as-in-cond-narrow '    var a: i32 = 200;
    if ((a as i8) < 0) { io.print_int(1); } else { io.print_int(0); }
    io.newline();'
gen W4/as-arg <<'Z'
module main;
import std.io;
fn f(x: i8) -> i16 { return x as i16; }
fn main() -> !void {
    var a: u64 = 18446744073709551615;
    io.print_int(f(a as i8) as i64);
    io.newline();
}
Z
gen W4/as-arg-narrow-ok <<'Z'
module main;
import std.io;
fn f(x: i8) -> i16 { return x as i16; }
fn main() -> !void {
    var a: i32 = 12;
    io.print_int(f(a as i8) as i64);
    io.newline();
}
Z
gen W4/as-return <<'Z'
module main;
import std.io;
fn g(x: i64) -> i8 { return x as i8; }
fn main() -> !void {
    io.print_int(g(0 - 1) as i64);
    io.newline();
}
Z
cast as-to-f64 '    var a: u8 = 200;
    io.print_float(a as f64);
    io.newline();'
cast as-from-f64 '    var a: f64 = 3.9;
    io.print_int((a as i8) as i64);
    io.newline();'
cast as-store-i8-max '    var a: i64 = 127;
    var b: i8 = a as i8;
    io.print_int(b as i64);
    io.newline();'
cast as-store-u8-256 '    var a: i64 = 256;
    var b: u8 = a as u8;
    io.print_int(b as i64);
    io.newline();'
cast as-in-middle '    var a: i64 = 300;
    io.print_int(((a as u8) as i32 + 1) as i64);
    io.newline();'
cast as-after-arith '    var a: i32 = 300;
    io.print_int((a + 1) as u8 as i64);
    io.newline();'

# ---------------------------------------------------------------- W5：无符号语义
uns() {
    gen "W5/$1" <<Z
module main;
import std.io;
fn main() -> !void {
$2
}
Z
}
uns u64-cmp-bare '    var a: u64 = 9223372036854775807;
    var b: u64 = 9223372036854775808;
    if (a < b) { io.print_int(1); } else { io.print_int(0); }
    io.newline();'
uns u64-cmp-add '    var a: u64 = 9223372036854775807;
    if (a + 1 > 0) { io.print_int(1); } else { io.print_int(0); }
    io.newline();'
uns u64-cmp-add-paren '    var a: u64 = 9223372036854775807;
    if ((a + 1) > 0) { io.print_int(1); } else { io.print_int(0); }
    io.newline();'
uns u64-cmp-mul '    var a: u64 = 4611686018427387904;
    if (a * 2 > 0) { io.print_int(1); } else { io.print_int(0); }
    io.newline();'
uns u64-cmp-sub-ok '    var a: u64 = 18446744073709551615;
    if (a - 1 > 5) { io.print_int(1); } else { io.print_int(0); }
    io.newline();'
uns u64-cmp-shift '    var a: u64 = 18446744073709551615;
    if (a >> 1 > 0) { io.print_int(1); } else { io.print_int(0); }
    io.newline();'
uns u64-cmp-nested-paren '    var a: u64 = 9223372036854775807;
    if (((a + 1)) > 0) { io.print_int(1); } else { io.print_int(0); }
    io.newline();'
uns u64-div-bare '    var a: u64 = 18446744073709551615;
    var b: u64 = 3;
    io.print_int((a / b) as i64);
    io.newline();'
uns u64-mod-bare '    var a: u64 = 18446744073709551615;
    var b: u64 = 7;
    io.print_int((a % b) as i64);
    io.newline();'
uns u64-div-sum '    var a: u64 = 9223372036854775807;
    var b: u64 = 9223372036854775807;
    io.print_int(((a + b) / 3) as i64);
    io.newline();'
uns u64-mod-sum '    var a: u64 = 9223372036854775807;
    var b: u64 = 9223372036854775807;
    io.print_int(((a + b) % 1000) as i64);
    io.newline();'
uns u64-shift-sum '    var a: u64 = 9223372036854775807;
    var b: u64 = 9223372036854775807;
    io.print_int(((a + b) >> 1) as i64);
    io.newline();'
uns u64-shift-bare '    var a: u64 = 18446744073709551615;
    io.print_int((a >> 1) as i64);
    io.newline();'
uns usize-div-sum '    var a: usize = 9223372036854775807;
    var b: usize = 9223372036854775807;
    io.print_int(((a + b) / 3) as i64);
    io.newline();'
uns usize-cmp-hi '    var a: usize = 18446744073709551615;
    if (a > 9223372036854775807) { io.print_int(1); } else { io.print_int(0); }
    io.newline();'
uns u32-cmp-sum '    var a: u32 = 2147483647;
    if (a + 1 > 0) { io.print_int(1); } else { io.print_int(0); }
    io.newline();'
uns u32-div-sum '    var a: u32 = 2147483647;
    var b: u32 = 2147483647;
    io.print_int(((a + b) / 3) as i64);
    io.newline();'
uns u8-cmp-bare '    var a: u8 = 255;
    if (a > 254) { io.print_int(1); } else { io.print_int(0); }
    io.newline();'
uns u8-div '    var a: u8 = 255;
    var b: u8 = 7;
    io.print_int((a / b) as i64);
    io.newline();'
uns u16-mod '    var a: u16 = 65535;
    io.print_int((a % 257) as i64);
    io.newline();'
uns u64-mod-const-pow2 '    var a: u64 = 18446744073709551615;
    io.print_int((a % 64) as i64);
    io.newline();'
uns u64-div-const '    var a: u64 = 18446744073709551615;
    io.print_int((a / 3) as i64);
    io.newline();'
uns i64-min-div-lit '    var a: i64 = 0 - 9223372036854775807 - 1;
    io.print_int((a / (0 - 1)) as i64);
    io.newline();'

# ---------------------------------------------------------------- W6：混合宽度
mx() {
    gen "W6/$1" <<Z
module main;
import std.io;
fn main() -> !void {
$2
}
Z
}
mx i32-i64-as '    var a: i32 = 2147483647;
    var b: i64 = 1;
    io.print_int((a as i64) + b);
    io.newline();'
mx u8-i32-as '    var a: u8 = 200;
    var b: i32 = 100;
    io.print_int(((a as i32) + b) as i64);
    io.newline();'
mx i8-u8-as '    var a: i8 = 0 - 1;
    var b: u8 = 2;
    io.print_int(((a as i32) + (b as i32)) as i64);
    io.newline();'
mx u32-u64-as '    var a: u32 = 4294967295;
    var b: u64 = 1;
    io.print_int(((a as u64) + b) as i64);
    io.newline();'
mx u32-overflow-as '    var a: u32 = 4294967295;
    io.print_int(((a + 0) * 2) as i64);
    io.newline();'
mx i32-narrow-down '    var a: i64 = 2147483648;
    var b: i32 = a as i32;
    io.print_int(b as i64);
    io.newline();'
mx implicit-mix '    var a: i32 = 1;
    var b: i64 = 2;
    io.print_int((a + b) as i64);
    io.newline();'
mx implicit-mix-narrow '    var a: i8 = 1;
    var b: u8 = 2;
    io.print_int((a + b) as i64);
    io.newline();'
mx lit-peer-i8 '    var a: i8 = 100;
    io.print_int((a + 27) as i64);
    io.newline();'
mx lit-peer-i8-over '    var a: i8 = 100;
    io.print_int((a + 100) as i64);
    io.newline();'
mx lit-peer-u8 '    var a: u8 = 200;
    io.print_int((a + 55) as i64);
    io.newline();'
mx lit-peer-u8-over '    var a: u8 = 200;
    io.print_int((a + 100) as i64);
    io.newline();'
mx usize-i32-as '    var a: usize = 18446744073709551615;
    var b: i32 = 2;
    io.print_int((a / (b as usize)) as i64);
    io.newline();'

# ---------------------------------------------------------------- W7：边界值 / 字面量越界
bnd() {
    gen "W7/$1" <<Z
module main;
import std.io;
fn main() -> !void {
$2
}
Z
}
for ty in i8 i16 i32 u8 u16 u32; do
    case $ty in
    i8) mx=127; mn='0 - 128' ;;
    i16) mx=32767; mn='0 - 32768' ;;
    i32) mx=2147483647; mn='0 - 2147483648' ;;
    u8) mx=255; mn=0 ;;
    u16) mx=65535; mn=0 ;;
    u32) mx=4294967295; mn=0 ;;
    esac
    bnd "$ty-max" '    var a: '"$ty"' = '"$mx"';
    io.print_int(a as i64);
    io.newline();'
    bnd "$ty-min" '    var a: '"$ty"' = '"$mn"';
    io.print_int(a as i64);
    io.newline();'
    bnd "$ty-max-minus1" '    var a: '"$ty"' = '"$mx"';
    a -= 1;
    io.print_int(a as i64);
    io.newline();'
done
bnd i8-lit-128 '    var a: i8 = 128;
    io.print_int(a as i64);
    io.newline();'
bnd i8-lit-neg129 '    var a: i8 = 0 - 129;
    io.print_int(a as i64);
    io.newline();'
bnd u8-lit-256 '    var a: u8 = 256;
    io.print_int(a as i64);
    io.newline();'
bnd u8-lit-neg1 '    var a: u8 = 0 - 1;
    io.print_int(a as i64);
    io.newline();'
bnd i16-lit-32768 '    var a: i16 = 32768;
    io.print_int(a as i64);
    io.newline();'
bnd u16-lit-65536 '    var a: u16 = 65536;
    io.print_int(a as i64);
    io.newline();'
bnd i32-lit-2147483648 '    var a: i32 = 2147483648;
    io.print_int(a as i64);
    io.newline();'
bnd u32-lit-4294967296 '    var a: u32 = 4294967296;
    io.print_int(a as i64);
    io.newline();'
bnd u8-zero-minus '    var a: u8 = 0;
    var b: u8 = 1;
    io.print_int((a - b) as i64);
    io.newline();'
bnd i8-min-neg '    var a: i8 = 0 - 128;
    io.print_int((0 - a) as i64);
    io.newline();'
bnd i16-min-div '    var a: i16 = 0 - 32768;
    var b: i16 = 0 - 1;
    io.print_int((a / b) as i64);
    io.newline();'
bnd i32-min-div '    var a: i32 = 0 - 2147483648;
    var b: i32 = 0 - 1;
    io.print_int((a / b) as i64);
    io.newline();'
bnd i32-min-mod '    var a: i32 = 0 - 2147483648;
    var b: i32 = 0 - 1;
    io.print_int((a % b) as i64);
    io.newline();'
bnd i8-min-mod '    var a: i8 = 0 - 128;
    var b: i8 = 0 - 1;
    io.print_int((a % b) as i64);
    io.newline();'
bnd i8-div-zero '    var a: i8 = 10;
    var b: i8 = 0;
    io.print_int((a / b) as i64);
    io.newline();'
bnd u8-mod-zero '    var a: u8 = 10;
    var b: u8 = 0;
    io.print_int((a % b) as i64);
    io.newline();'
bnd u64-div-zero '    var a: u64 = 10;
    var b: u64 = 0;
    io.print_int((a / b) as i64);
    io.newline();'

# ---------------------------------------------------------------- W8：移位
for ty in i8 i16 i32 u8 u16 u32 i64 u64; do
    case $ty in
    i8) w=8; mx=127; mxs=100 ;;
    i16) w=16; mx=32767; mxs=30000 ;;
    i32) w=32; mx=2147483647; mxs=2000000000 ;;
    u8) w=8; mx=255; mxs=200 ;;
    u16) w=16; mx=65535; mxs=60000 ;;
    u32) w=32; mx=4294967295; mxs=2000000000 ;;
    i64) w=64; mx=9223372036854775807; mxs=9223372036854775807 ;;
    u64) w=64; mx=18446744073709551615; mxs=18446744073709551615 ;;
    esac
    wm=$((w - 1))
    gen "W8/$ty/shl-1-mid" <<Z
module main;
import std.io;
fn main() -> !void {
    var a: $ty = $mx;
    io.print_int((a << 1) as i64);
    io.newline();
}
Z
    gen "W8/$ty/shl-1-paren" <<Z
module main;
import std.io;
fn main() -> !void {
    var a: $ty = $mx;
    io.print_int(((a) << 1) as i64);
    io.newline();
}
Z
    gen "W8/$ty/shl-1-store" <<Z
module main;
import std.io;
fn main() -> !void {
    var a: $ty = $mx;
    var b: $ty = a << 1;
    io.print_int(b as i64);
    io.newline();
}
Z
    gen "W8/$ty/shr-1" <<Z
module main;
import std.io;
fn main() -> !void {
    var a: $ty = $mx;
    io.print_int((a >> 1) as i64);
    io.newline();
}
Z
    gen "W8/$ty/shl-limit-ok" <<Z
module main;
import std.io;
fn main() -> !void {
    var a: $ty = 3;
    io.print_int((a << $wm) as i64);
    io.newline();
}
Z
    gen "W8/$ty/shl-limit-over" <<Z
module main;
import std.io;
fn main() -> !void {
    var a: $ty = 3;
    io.print_int((a << $w) as i64);
    io.newline();
}
Z
    gen "W8/$ty/shl-var" <<Z
module main;
import std.io;
fn main() -> !void {
    var a: $ty = $mxs;
    var k: u32 = 1;
    io.print_int((a << k) as i64);
    io.newline();
}
Z
    gen "W8/$ty/shl-in-cmp" <<Z
module main;
import std.io;
fn main() -> !void {
    var a: $ty = $mxs;
    if ((a << 1) > 0) { io.print_int(1); } else { io.print_int(0); }
    io.newline();
}
Z
done
gen "W8/cast-shl-limit-over" <<'Z'
module main;
import std.io;
fn main() -> !void {
    var a: i64 = 200;
    io.print_int(((a as i8) << 8) as i64);
    io.newline();
}
Z
gen "W8/cast-shl-ok" <<'Z'
module main;
import std.io;
fn main() -> !void {
    var a: i64 = 100;
    io.print_int(((a as i8) << 1) as i64);
    io.newline();
}
Z
gen "W8/shl-chain" <<'Z'
module main;
import std.io;
fn main() -> !void {
    var a: u8 = 1;
    io.print_int(((a << 7) << 1) as i64);
    io.newline();
}
Z
gen "W8/shl-compound" <<'Z'
module main;
import std.io;
fn main() -> !void {
    var a: u8 = 200;
    a <<= 1;
    io.print_int(a as i64);
    io.newline();
}
Z

# ---------------------------------------------------------------- W9：条件与分支
cnd() {
    gen "W9/$1" <<Z
module main;
import std.io;
fn main() -> !void {
$2
}
Z
}
cnd i8-if '    var a: i8 = 0 - 1;
    if (a < 0) { io.print_int(1); } else { io.print_int(0); }
    io.newline();'
cnd u8-if '    var a: u8 = 255;
    if (a > 0) { io.print_int(1); } else { io.print_int(0); }
    io.newline();'
cnd i8-sum-cond '    var a: i8 = 100;
    var b: i8 = 100;
    if (a + b > 0) { io.print_int(1); } else { io.print_int(0); }
    io.newline();'
cnd i8-while-bound '    var i: i8 = 0;
    var c: i32 = 0;
    while (i < 100) { i += 1; c += 1; }
    io.print_int(c as i64);
    io.newline();'
cnd u8-while-bound '    var i: u8 = 0;
    var c: i32 = 0;
    while (i < 200) { i += 1; c += 1; }
    io.print_int(c as i64);
    io.newline();'
cnd i8-eq '    var a: i8 = 127;
    if (a == 127) { io.print_int(1); } else { io.print_int(0); }
    io.newline();'
cnd u16-gt '    var a: u16 = 65535;
    if (a >= 65535) { io.print_int(1); } else { io.print_int(0); }
    io.newline();'
cnd u32-gt '    var a: u32 = 4294967295;
    if (a > 0) { io.print_int(1); } else { io.print_int(0); }
    io.newline();'
cnd i32-if-else-narrow '    var a: i32 = 2000000000;
    var b: i8 = 5;
    if (a > 0) { b += 1; } else { b -= 1; }
    io.print_int(b as i64);
    io.newline();'
cnd i8-if-else-over '    var a: i32 = 1;
    var b: i8 = 127;
    if (a > 0) { b += 1; } else { b -= 1; }
    io.print_int(b as i64);
    io.newline();'
cnd u8-cmp-lit '    var a: u8 = 255;
    if (a > 254) { io.print_int(1); } else { io.print_int(0); }
    io.newline();'
cnd i32-cond-div '    var a: i32 = 100;
    var b: i32 = 10;
    if (a / b > 5) { io.print_int(1); } else { io.print_int(0); }
    io.newline();'

# ------------------------------------------------- W10：与优化器的交互
opt() {
    gen "W10/$1" <<Z
module main;
import std.io;
fn main() -> !void {
$2
}
Z
}
opt i32-acc-ok '    var i: i32 = 0;
    var s: i32 = 0;
    while (i < 1000) { s += i; i += 1; }
    io.print_int(s as i64);
    io.newline();'
opt i32-acc-over '    var i: i32 = 0;
    var s: i32 = 0;
    while (i < 100000) { s += i; i += 1; }
    io.print_int(s as i64);
    io.newline();'
opt u32-acc-over '    var i: u32 = 0;
    var s: u32 = 0;
    while (i < 100000) { s += i; i += 1; }
    io.print_int(s as i64);
    io.newline();'
opt i32-sq-over '    var i: i32 = 0;
    var s: i32 = 0;
    while (i < 10000) { s += i * i; i += 1; }
    io.print_int(s as i64);
    io.newline();'
opt i64-acc '    var i: i64 = 0;
    var s: i64 = 0;
    while (i < 100000) { s += i; i += 1; }
    io.print_int(s);
    io.newline();'
opt u64-acc '    var i: u64 = 0;
    var s: u64 = 0;
    while (i < 100000) { s += i * i; i += 1; }
    io.print_int(s as i64);
    io.newline();'
opt nock-lt-limit '    var i: i32 = 2147483646;
    var c: i32 = 0;
    while (i < 2147483647) { i += 1; c += 1; }
    io.print_int(c as i64);
    io.newline();'
opt nock-le-limit '    var i: i32 = 2147483647;
    var c: i32 = 0;
    while (i <= 2147483647) { i += 1; c += 1; }
    io.print_int(c as i64);
    io.newline();'
opt nock-le-limit-1 '    var i: i32 = 2147483646;
    while (i <= 2147483647) { i += 1; }
    io.print_int(i as i64);
    io.newline();'
opt nock-le-safe '    var i: i32 = 0;
    var c: i32 = 0;
    while (i <= 100) { i += 1; c += 1; }
    io.print_int(c as i64);
    io.newline();'
opt nock-ge-safe '    var i: i32 = 10;
    var c: i32 = 0;
    while (i >= 0) { i -= 1; c += 1; }
    io.print_int(c as i64);
    io.newline();'
opt nock-u32-le '    var i: u32 = 4294967295;
    var c: i32 = 0;
    while (i <= 4294967295) { i += 1; c += 1; }
    io.print_int(c as i64);
    io.newline();'
opt cf-le-i32 '    var i: i32 = 2147483640;
    var s: i32 = 0;
    while (i <= 2147483647) { s = s + 1; i += 1; }
    io.print_int(s as i64);
    io.newline();'
opt cf-le-u32 '    var i: u32 = 4294967290;
    var s: u32 = 0;
    while (i <= 4294967295) { s = s + 1; i += 1; }
    io.print_int(s as i64);
    io.newline();'
opt cf-lt-i32 '    var i: i32 = 0;
    var s: i32 = 0;
    while (i < 100000) { s = s + i; i += 1; }
    io.print_int(s as i64);
    io.newline();'
opt cf-pow2-u8 '    var i: u8 = 0;
    var s: u8 = 1;
    while (i < 9) { s = s << 1; i += 1; }
    io.print_int(s as i64);
    io.newline();'
opt cf-pow2-i32 '    var i: i32 = 0;
    var s: i32 = 1;
    while (i < 40) { s = s << 1; i += 1; }
    io.print_int(s as i64);
    io.newline();'
opt narrow-in-loop '    var i: i32 = 0;
    var s: i32 = 0;
    while (i < 100) { var k: i8 = 5; s += k as i32; i += 1; }
    io.print_int(s as i64);
    io.newline();'
opt u8-acc-in-loop '    var i: i32 = 0;
    var s: u8 = 120;
    while (i < 10) { s += 1; i += 1; }
    io.print_int(s as i64);
    io.newline();'
opt u8-counter-le '    var i: u8 = 255;
    var c: i32 = 0;
    while (i <= 255) { i += 1; c += 1; }
    io.print_int(c as i64);
    io.newline();'
opt i16-acc-loop '    var i: i32 = 0;
    var s: i16 = 30000;
    while (i < 5) { s += 1000; i += 1; }
    io.print_int(s as i64);
    io.newline();'
opt i32-div-loop '    var i: i32 = 0;
    var s: i32 = 1000000;
    while (i < 10) { s /= 2; i += 1; }
    io.print_int(s as i64);
    io.newline();'
opt u32-div-loop '    var i: u32 = 0;
    var s: u32 = 4000000000;
    while (i < 3) { s /= 3; i += 1; }
    io.print_int(s as i64);
    io.newline();'
opt i32-mod-loop '    var i: i32 = 0;
    var s: i32 = 0;
    while (i < 100) { s += (i * 7) % 13; i += 1; }
    io.print_int(s as i64);
    io.newline();'

# ------------------------------------------------- W11：参数/返回/字段/元素/泛型
agg() {
    gen "W11/$1" <<Z
$2
Z
}
agg param-add-trap 'fn f(x: i8) -> i8 { return x + 1; }
fn main() -> !void {
    io.print_int(f(127) as i64);
    io.newline();
}' 
agg param-add-ok 'fn f(x: i8) -> i8 { return x + 1; }
fn main() -> !void {
    io.print_int(f(5) as i64);
    io.newline();
}'
agg param-two-trap 'fn f(x: i8, y: i8) -> i8 { return x + y; }
fn main() -> !void {
    io.print_int(f(100, 100) as i64);
    io.newline();
}'
agg ret-u8-trap 'fn f(x: u8) -> u8 { return x * 2; }
fn main() -> !void {
    io.print_int(f(200) as i64);
    io.newline();
}'
agg ret-u8-ok 'fn f(x: u8) -> u8 { return x / 2; }
fn main() -> !void {
    io.print_int(f(200) as i64);
    io.newline();
}'
agg ret-i16-trap 'fn f(x: i16) -> i16 { return x + x; }
fn main() -> !void {
    io.print_int(f(30000) as i64);
    io.newline();
}'
agg field-add-trap 'struct P { n: i8 }
fn main() -> !void {
    var p = P { n: 127 };
    io.print_int((p.n + 1) as i64);
    io.newline();
}'
agg field-add-ok 'struct P { n: i8 }
fn main() -> !void {
    var p = P { n: 12 };
    io.print_int((p.n + 1) as i64);
    io.newline();
}'
agg field-store-trap 'struct P { n: i8 }
fn main() -> !void {
    var p = P { n: 120 };
    p.n = p.n + 20;
    io.print_int(p.n as i64);
    io.newline();
}'
agg field-compound 'struct P { n: i8 }
fn main() -> !void {
    var p = P { n: 120 };
    p.n += 20;
    io.print_int(p.n as i64);
    io.newline();
}'
agg arr-u8-add-trap 'fn main() -> !void {
    var a: [4]u8 = [4]u8{ 250, 0, 0, 0 };
    io.print_int((a[0] + 10) as i64);
    io.newline();
}'
agg arr-u8-add-ok 'fn main() -> !void {
    var a: [4]u8 = [4]u8{ 250, 0, 0, 0 };
    io.print_int((a[0] + 5) as i64);
    io.newline();
}'
agg arr-u8-store-trap 'fn main() -> !void {
    var a: [4]u8 = [4]u8{ 250, 0, 0, 0 };
    a[1] = a[0] + 10;
    io.print_int(a[1] as i64);
    io.newline();
}'
agg arr-i8-add-trap 'fn main() -> !void {
    var a: [4]i8 = [4]i8{ 0 - 100, 0, 0, 0 };
    io.print_int((a[0] - 100) as i64);
    io.newline();
}'
agg slice-u8 'fn main() -> !void {
    var a: [4]u8 = [200u8, 0u8, 0u8, 0u8];
    var s = a[0..2];
    io.print_int((s[0] + 100) as i64);
    io.newline();
}'
agg opt-i8-payload 'fn main() -> !void {
    var x: ?i8 = 100;
    if (x) |v| { io.print_int((v + 100) as i64); } else { io.print_int(0); }
    io.newline();
}'
agg opt-i8-payload-ok 'fn main() -> !void {
    var x: ?i8 = 100;
    if (x) |v| { io.print_int((v + 27) as i64); } else { io.print_int(0); }
    io.newline();
}'
agg generic-i8 'fn id<T>(x: T) -> T { return x; }
fn main() -> !void {
    io.print_int((id(127 as i8) as i64));
    io.newline();
}'
agg generic-u8 'fn id<T>(x: T) -> T { return x; }
fn main() -> !void {
    io.print_int((id(255 as u8) as i64));
    io.newline();
}'
agg fn-u64-ret-cmp 'fn w() -> u64 { return 18446744073709551615; }
fn main() -> !void {
    if (w() + 1 > 0) { io.print_int(1); } else { io.print_int(0); }
    io.newline();
}'

# ---------------------------------------------------------------- W12：各族语义
sem() {
    gen "W12/$1" <<Z
module main;
import std.io;
fn main() -> !void {
$2
}
Z
}
sem bit-and-i8 '    var a: i8 = 0 - 1;
    io.print_int((a & 127) as i64);
    io.newline();'
sem bit-or-u8 '    var a: u8 = 128;
    io.print_int((a | 15) as i64);
    io.newline();'
sem bit-xor-u8 '    var a: u8 = 255;
    io.print_int((a ^ 15) as i64);
    io.newline();'
sem bit-and-u64 '    var a: u64 = 18446744073709551615;
    io.print_int((a & 255) as i64);
    io.newline();'
sem bit-or-u64 '    var a: u64 = 9223372036854775808;
    io.print_int((a | 1) as i64);
    io.newline();'
sem bit-cmp-u8 '    var a: u8 = 128;
    if ((a & 128) == 128) { io.print_int(1); } else { io.print_int(0); }
    io.newline();'
sem neg-i8-min '    var a: i8 = 0 - 128;
    io.print_int((0 - a) as i64);
    io.newline();'
sem neg-i8-ok '    var a: i8 = 5;
    io.print_int((0 - a) as i64);
    io.newline();'
sem neg-u8 '    var a: u8 = 200;
    io.print_int((0 - a) as i64);
    io.newline();'
sem div-i8-neg '    var a: i8 = 0 - 128;
    var b: i8 = 3;
    io.print_int((a / b) as i64);
    io.newline();'
sem mod-i8-neg '    var a: i8 = 0 - 127;
    var b: i8 = 2;
    io.print_int((a % b) as i64);
    io.newline();'
sem div-u32-max '    var a: u32 = 4294967295;
    var b: u32 = 4294967295;
    io.print_int((a / b) as i64);
    io.newline();'
sem div-i32-min-store '    var a: i32 = 0 - 2147483648;
    var b: i32 = 0 - 1;
    var c: i32 = a / b;
    io.print_int(c as i64);
    io.newline();'
sem div-i8-compound-min '    var a: i8 = 0 - 128;
    a /= (0 - 1);
    io.print_int(a as i64);
    io.newline();'
sem div-i32-compound '    var a: i32 = 100;
    a /= 7;
    io.print_int(a as i64);
    io.newline();'
sem mod-i32-compound '    var a: i32 = 100;
    a %= 7;
    io.print_int(a as i64);
    io.newline();'
sem u8-shift-store '    var a: u8 = 200;
    var b: u8 = a << 1;
    io.print_int(b as i64);
    io.newline();'
sem u16-shift-store '    var a: u16 = 60000;
    var b: u16 = a << 1;
    io.print_int(b as i64);
    io.newline();'
sem i32-shift-store '    var a: i32 = 2000000000;
    var b: i32 = a << 1;
    io.print_int(b as i64);
    io.newline();'
sem i64-shift-store '    var a: i64 = 9223372036854775807;
    var b: i64 = a << 1;
    io.print_int(b as i64);
    io.newline();'
sem u64-shift-store '    var a: u64 = 18446744073709551615;
    var b: u64 = a << 1;
    io.print_int(b as i64);
    io.newline();'

echo "--- 共 $n_all 条；开始双通道编译 ---"

# 阶段 1：参考通道（并行）
xargs -P "$JOBS" -I{} sh -c '"$1" build "$2" -o "$3" >"${3%.ref}.log" 2>&1; echo "$?" > "${3%.ref}.rc"' \
    _ "$Z" "$D/src/{}.z" "$D/ref/{}.ref" < "$D/ids.txt"
# 阶段 2：自举通道（并行）
Z_SELF_BACKEND="$SB" xargs -P "$JOBS" -I{} sh -c 'Z_SELF_BACKEND="$1" "$2" build --cc=self "$3" -o "$4" >"${4%.self}.slog" 2>&1; echo "$?" > "${4%.self}.src"' \
    _ "$SB" "$Z" "$D/src/{}.z" "$D/self/{}.self" < "$D/ids.txt"

# 阶段 3：跑 + 逐条判据（stdout / stderr **分开**比）
n_ok=0
n_wrong=0
n_ft=0
n_mt=0
n_to=0
n_bf=0
n_kn=0
n_sa=0
n_raw=0
first_bad=""
while read -r id; do
    rrc=$(cat "$D/ref/$id.rc" 2>/dev/null || echo 9)
    if [ "$rrc" != 0 ]; then
        ssrc=$(cat "$D/self/$id.src" 2>/dev/null || echo 9)
        if [ "$ssrc" = 0 ]; then
            n_sa=$((n_sa + 1))
            printf '%-46s | REFREJECT-SELFACCEPT（参考前端拒绝、自举照收；历史契约，不计入失败）\n' "${id#*-}"
        else
            n_kn=$((n_kn + 1))
            printf '%-46s | REFREJECT（两侧都拒绝；无对照，不计入失败）\n' "${id#*-}"
        fi
        continue
    fi
    ssrc=$(cat "$D/self/$id.src" 2>/dev/null || echo 9)
    if [ "$ssrc" != 0 ]; then
        if grep -q "error\[E09" "$D/self/$id.slog" 2>/dev/null; then
            n_bf=$((n_bf + 1))
            printf '%-46s | SELFREFUSE: %s\n' "${id#*-}" \
                "$(grep -m1 'error\[E09' "$D/self/$id.slog" | cut -c1-96)"
        else
            n_raw=$((n_raw + 1))
            [ -z "$first_bad" ] && first_bad="$id (零诊断失败)"
            printf '%-46s | **REFUSED-RAW**（自举通道失败但没有具名诊断）\n' "${id#*-}"
        fi
        continue
    fi
    chmod +x "$D/ref/$id.ref" "$D/self/$id.self" 2>/dev/null
    timeout "$TMO" "$D/ref/$id.ref" >"$D/ref/$id.out" 2>"$D/ref/$id.err"; rr=$?
    timeout "$TMO" "$D/self/$id.self" >"$D/self/$id.out" 2>"$D/self/$id.err"; sr=$?
    # **stdout / stderr 用 `cmp` 比文件**，不用 `$( )`：命令替换会把**尾部换行**吃掉，
    # 于是"我们多打一个空行"这类差异会被静默吞掉（本文件第一版就是这么漏掉了一个
    # panic 消息长度 off-by-one 的）。
    ro=$(cat "$D/ref/$id.out" 2>/dev/null)
    so=$(cat "$D/self/$id.out" 2>/dev/null)
    if [ "$sr" = "124" ]; then
        if [ "$rr" != "0" ]; then
            # 参考陷阱、我们死循环 ⇒ 这就是**漏掉陷阱**（不是"不可观测"）
            n_mt=$((n_mt + 1))
            v="**MISSINGTRAP**（参考 rc=$rr，我们超时）"
        else
            n_to=$((n_to + 1))
            v="TIMEOUT"
        fi
    elif [ "$rr" = "124" ]; then
        n_to=$((n_to + 1))
        v="TIMEOUT(ref)"
    elif [ "$rr" = "0" ] && [ "$sr" != "0" ]; then
        n_ft=$((n_ft + 1))
        v="**FALSETRAP**"
    elif [ "$rr" != "0" ] && [ "$sr" = "0" ]; then
        n_mt=$((n_mt + 1))
        v="**MISSINGTRAP**"
    elif [ "$rr" != "$sr" ]; then
        n_wrong=$((n_wrong + 1))
        v="**WRONG(rc)**"
    elif ! cmp -s "$D/ref/$id.out" "$D/self/$id.out"; then
        n_wrong=$((n_wrong + 1))
        v="**WRONG(stdout)**"
    elif ! cmp -s "$D/ref/$id.err" "$D/self/$id.err"; then
        n_wrong=$((n_wrong + 1))
        v="**WRONG(stderr)**"
    else
        n_ok=$((n_ok + 1))
        v=OK
    fi
    case "$v" in
    OK*) ;;
    *) [ -z "$first_bad" ] && first_bad="$id" ;;
    esac
    ro1=$(printf '%s' "$ro" | tr '\n' ' ')
    so1=$(printf '%s' "$so" | tr '\n' ' ')
    printf '%-46s | ref %-3s %-18s | self %-3s %-18s | %s\n' \
        "${id#*-}" "$rr" "$(printf '%s' "$ro1" | cut -c1-18)" "$sr" "$(printf '%s' "$so1" | cut -c1-18)" "$v"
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
echo "   REFREJECT    $n_kn（两侧都编不出来，无对照，不计入失败）"
echo "   REFREJECT-SELFACCEPT $n_sa（参考前端拒绝、自举照收；--cc=self 的历史契约）"
[ -n "$first_bad" ] && echo "   首个异常：$first_bad"
if [ "$n_wrong" -eq 0 ] && [ "$n_ft" -eq 0 ] && [ "$n_mt" -eq 0 ] && [ "$n_raw" -eq 0 ] && [ "$n_to" -eq 0 ]; then
    echo "RESULT: PASS（错值/假陷阱/漏陷阱/零诊断失败 = 0）"
    exit 0
fi
echo "RESULT: FAIL（有错值/假陷阱/漏陷阱/零诊断失败/超时，见上表）"
exit 1
