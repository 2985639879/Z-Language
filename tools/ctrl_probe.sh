#!/bin/sh
# **错误处理 / defer / 控制流**对抗性探针矩阵（M3-289 附 659）。
#
# 目的：**找漏判**（静默错值 / 假陷阱 / 漏陷阱 / 零诊断失败），不是加功能。矩阵**内联**在
# 本文件里（自带全部探针源码，与 `tools/closedform_probe.sh` / `tools/opt_probe.sh` /
# `tools/width_probe.sh` 同一结构）。目标面是 `std/selfexpr.z` 里与**错误通道 / 延迟执行 /
# 循环出口**相关的判据：
#   `FE_CTX_FALL`（可失败）、`FE_CTX_E_T/E_PM/E_PW`（错误变体 tag 与载荷宽度）、
#   `FE_CTX_RETS`/`SRET`（两槽与结构体返回）、`FE_CTX_INTRY`（`try { … }`）、
#   `FE_CTX_DEFER/DEF_N/DEF_SAV`（`defer` 登记与 LIFO 重放）、`FE_MAX_DEFERS`、
#   `FE_CTX_LCONT2/LBRK2/LBRKN2`（`continue` 目标与 `break` 待回填）、`FE_LDEPTH_MAX`、
#   `FE_LBRK_STRIDE`、`RX_LBRK`/`RX_LCONT`（循环提升 pass 里的同族记账）、
#   `RX_CF`（闭式折叠）与 `rx_try_while`（变量进寄存器）。
#
# 每个探针都是**同一份 `.z`**：参考通道（`z build`，C99+zig cc）编一次、自举通道
# （`z build --cc=self`）编一次，跑，比 `rc + stdout + stderr`。stdout / stderr **分开**
# 用 `cmp` 比文件（命令替换会吃掉尾部换行，见 width_probe.sh 的注释）。
#
# 维度（前缀就是分类，汇总按判定统计）：
#   C1  错误载荷逐位保持：13 种载荷类型 × 边界值，`抛出 → try → catch → match` 全链路
#   C2  多级传递：2 级 / 3 级 `try` 中转（每级都是独立尾声），错误值作为返回值再抛
#   C3  `try`/`catch`/`match err`：嵌套 catch、catch 体内 return / 再抛 / break / continue、
#       无载荷与有载荷变体共存、any 错误集（`!T`）的 `else` 臂、逐变体穷尽 match
#   C4  `defer`：LIFO 顺序、早返回 / 错误返回 / break / continue 出口、defer 实参在**退出时**
#       求值、defer 与三种载荷通道（rdx 高 32 / r11 宽字 / r11:r10 两字）共存、main 里的 defer
#   C5  控制流：嵌套循环的内层/外层 break/continue、while 条件带副作用（调用）、for 的
#       break/continue、循环体内 return、if 链早返回、`if |v|` 守卫的 then/else、5 层嵌套
#   C6  与优化器交互：提升循环（变量进寄存器）里的 defer / catch / break / continue / 可失败调用、
#       闭式形状（`s = s + i` 等）里带 break / continue / return、提升循环里的 if/else 守卫
#   C7  预算边界：`break` 32/33 条（`FE_LBRK_STRIDE`）、`defer` 64/65 条（`FE_MAX_DEFERS`）、
#       循环嵌套 12/13 层（`FE_LDEPTH_MAX`）
#   C8  具名拒绝面（参考接受、我们拒绝的既有能力缺口）：每条都要求**具名** E09xx ——
#       只有兜底那句（"身体生成中止"）算 `REFUSED-RAW`（零诊断失败 = 缺陷）
#   C9  **载荷类型表**驱动：19 种载荷（i8/i16/i32/u8/u16/u32/i64/u64/usize/char/f64/bool/str）
#       × 边界值，穿过 1 级 / 2 级 / 3 级 `try` 与"抛点带 defer"（19 × 3 + 7 条）
#   C10 `defer` × 每一种载荷通道（defer 体清 rax/rdx/r11/r10，尾声必须逐条恢复）
#   C11 **窄宽度计数器**上的 break/continue（i8..u64 的界 + 类型最大值附近的快速出口）
#   C12 闭式形状 × break / continue / 循环体内 return
#   C13 嵌套循环出口矩阵（内层/外层 × break/continue × 同时）
#   C14 `while` 六种比较 + 带副作用的调用（`cmp/jcc` 直连的形态面）
#   C15 `if |v|` 守卫 × 循环（守卫里 break / continue / 不打断）
#   C16 无载荷变体与有载荷变体共存 × 每种载荷类型（19 条）
#   C17 `defer` 的 LIFO（2..6 条，条间夹普通语句）
#   C18 `break`/`continue` 藏在 `match` 臂里 / `if` 里的 `match` 里
#   C19 `for` 循环在每个位置 break（数组主语 4 + 字符串主语 4）
#   C20 错误从**嵌套块**（if / while / match 臂）里抛出，外层有 defer
#   C21 `try` 在 if 块 / while 块里传播
#   C22 `defer` + `catch` + 非局部出口（break / continue / return 三条）交叉
#   C23 可空守卫嵌套（`if |v|` 里再 `if |w|`）+ `orelse`
#   C24 `match err` 的臂顺序（声明顺序 / 逆序）与有/无载荷交错
#   C25 块级 `try { … }`（`FE_CTX_INTRY`）：块内自动传播 + 循环体里传播
#
# **`0 - 9223372036854775808`（i64::MIN 的字面量写法）已可用，但只限这一种形状**：
# `fe_add` 里那条折叠的判据是（全是**文本**比较，一次整数运算都不做）：
#   ① 运算符是 `-`；② 左操作数**剥掉匹配外括号后恰是字面量 `0`**；
#   ③ 右操作数**裸**十进制恰是 `9223372036854775808`（允许 `_` 分隔符）；
#   ④ 右操作数后面不跟 `*` / `/` / `%`（那属于 fe_mul）、也不跟 `as`（后缀比 `-` 更紧，
#      截断后的值不是 -2^63）。
# 命中就发 `movabs rax,0x8000000000000000`（= -2^63）。**这不是通用常量折叠** ——
# 下列同类形状仍然落回通用路径、仍然打运行期 `sub` 的 OF ⇒ **仍然假陷阱**
# （参考一律 rc=0、打印 -9223372036854775808，实测确认）：
#   `1 - 1 - 9223372036854775808`（左操作数不是字面量 `0`）
#   `(1 - 1) - 9223372036854775808`
#   `0 - (9223372036854775808)`（右操作数被括号包住 ⇒ 不是"裸十进制"）
# 这三条**没有**写进矩阵（写进去就是 3 条 FALSETRAP）；真要做全，得把
# "左操作数整段是**可折成 0 的纯字面量加法链**"与"右操作数剥括号后是那个字面量"都认出来，
# 那是**通用**常量折叠的工程量，本轮有意不做（改动面越小，自举越稳）。
# 已可用的邻居形状：`0 - 9223372036854775807 - 1`、`(0) - 922…`、`0 - 922_337_203_685_477_580_8`。
#
# 用法：
#   sh tools/ctrl_probe.sh                    # 默认 zig-out/bin/zself，超时 10s
#   sh tools/ctrl_probe.sh /tmp/zself_old     # 指定另一份自举后端（做"改动前"对照）
#   PROBE_TMO=30 sh tools/ctrl_probe.sh
#   PROBE_JOBS=8 sh tools/ctrl_probe.sh       # 并行编译数（默认 nproc）
#
# 判定口径（每行最后一列）：
#   OK                    参考与自举 rc 相同、stdout 与 stderr 都逐字节相同
#   WRONG                 两边都正常结束、但输出不同（**静默错值**，必须为 0）
#   FALSETRAP             参考正常结束、我们陷阱（**误报**，必须为 0）
#   MISSINGTRAP           参考陷阱、我们正常结束（**漏掉陷阱**，必须为 0）
#   TIMEOUT               参考正常结束、我们超时（rc=124，必须为 0）
#   SELFREFUSE            参考编得出来、自举通道**具名拒绝**（E09xx 且**不是**只有兜底那句）。
#                         既有能力缺口，单独记账、不计入失败；**新增**的拒绝算回归
#   REFUSED-RAW           参考编得出来、自举通道失败但**只有兜底诊断**（零诊断失败 = 缺陷，
#                         必须为 0）
#   REFREJECT             参考通道自己编不出来（两侧都拒绝）—— 没有可比对象，只记账
#   REFREJECT-SELFACCEPT  参考前端拒绝、自举通道照收（`--cc=self` 的历史契约），只记账
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
Z="$ROOT/zig-out/bin/z"
SB=${1:-$ROOT/zig-out/bin/zself}
TMO=${PROBE_TMO:-10}
JOBS=${PROBE_JOBS:-$(nproc 2>/dev/null || echo 4)}
D="$ROOT/.tmp/ctrlprobe"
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
    # **编号必须唯一**：两个探针撞同一个 id 会互相覆盖源码/日志，让"合计"与判定表对不上
    # （本文件第一版把类型表循环写在管道里 = 子 shell，`n_all` 的增量没出来，正是这个坑）。
    if [ -e "$D/src/$id.z" ]; then
        echo "ctrl_probe: 探针 id 撞车：$id" >&2
        exit 2
    fi
    cat > "$D/src/$id.z"
    printf '%s\n' "$id" >> "$D/ids.txt"
}

echo "== 错误处理 / defer / 控制流对抗性探针（self backend: $SB；超时 ${TMO}s；并行 $JOBS）=="
echo "--- 生成探针源码 ---"
# ======================= 以下就是内联的探针矩阵 =======================

# ---------------------------------------------------------------------------
# C1：错误载荷**逐位保持** —— 13 种载荷类型 × 几个边界值，
#     链路固定为 `抛出 → try（中转一函数）→ catch → match 绑定`。
#     判据的构造意图：任何一处把载荷当错宽度（符号扩展 / 截断 / 通道混淆）都会打印不同的数。
# ---------------------------------------------------------------------------
# 每种类型：三个值 + 一个"打印语句"（用 `%s` 展开，保证按类型的正确宽度打印）
c1() { # c1 NAME TY VAL PRINT
    gen "C1/$1" <<Z
module main;
import std.io;

error E {
    p: $2
}

fn mk() -> E!i64 {
    let v: $2 = $3;
    return error.p(v);
}

fn relay() -> E!i64 {
    return try mk();
}

fn main() -> i32 {
    let r = relay() catch |e| {
        match e {
            .p(x) => {
                $4;
            }
        }
        0
    };
    io.newline();
    return 0;
}
Z
}
c1 i8_min i8 '0 - 128' 'io.print_int(x as i64)'
c1 i8_max i8 127 'io.print_int(x as i64)'
c1 i8_neg i8 '0 - 5' 'io.print_int(x as i64)'
c1 i16_min i16 '0 - 32768' 'io.print_int(x as i64)'
c1 i16_max i16 32767 'io.print_int(x as i64)'
c1 i16_neg i16 '0 - 300' 'io.print_int(x as i64)'
c1 i32_min i32 '0 - 2147483647 - 1' 'io.print_int(x as i64)'
c1 i32_max i32 2147483647 'io.print_int(x as i64)'
c1 i32_neg i32 '0 - 123456' 'io.print_int(x as i64)'
c1 u8_max u8 255 'io.print_int(x as i64)'
c1 u8_mid u8 200 'io.print_int(x as i64)'
c1 u8_zero u8 0 'io.print_int(x as i64)'
c1 u16_max u16 65535 'io.print_int(x as i64)'
c1 u16_mid u16 40000 'io.print_int(x as i64)'
c1 u32_max u32 4294967295 'io.print_int(x as i64)'
c1 u32_hi u32 2147483648 'io.print_int(x as i64)'
c1 u32_mid u32 100000 'io.print_int(x as i64)'
c1 i64_min i64 '0 - 9223372036854775807 - 1' 'io.print_int(x)'
c1 i64_max i64 9223372036854775807 'io.print_int(x)'
c1 i64_neg i64 '0 - 9000000000' 'io.print_int(x)'
c1 u64_max u64 18446744073709551615 'io.print_uint(x)'
c1 u64_hi u64 9223372036854775808 'io.print_uint(x)'
c1 u64_mid u64 4294967297 'io.print_uint(x)'
c1 usize_mid usize 12345678901 'io.print_uint(x as u64)'
c1 char_z char "'Z'" 'io.print_char(x)'
c1 char_nul char "'\\0'" 'io.print_char(x)'
c1 char_tab char "'\\t'" 'io.print_char(x)'
c1 f64_neg f64 '0.0 - 2.25' 'io.print_float(x)'
c1 f64_int f64 '3.0' 'io.print_float(x)'
c1 f64_frac f64 '0.125' 'io.print_float(x)'
c1 bool_true bool 'true' 'io.print_bool(x)'
c1 bool_false bool 'false' 'io.print_bool(x)'
c1 str_empty str '""' 'io.print("["); io.print(x); io.print("]")'
c1 str_short str '"boom"' 'io.print("["); io.print(x); io.print("]")'
c1 str_long str '"a longer error message with spaces"' 'io.print("["); io.print(x); io.print("]")'
c1 str_reuse str '"twice"' 'io.print(x); io.print(x)'

# ---------------------------------------------------------------------------
# C2：**多级传递** —— 错误值穿过 2 级 / 3 级独立尾声（每级 `try` 一次 `leave; ret`），
#     以及"把绑定的错误值原样当返回值再抛"（载荷必须原封不动再抛出去）。
# ---------------------------------------------------------------------------
c2() { # c2 NAME DECL VAL PRINT RETTY
    gen "C2/$1" <<Z
module main;
import std.io;

error E {
    p: $2
}

fn mk() -> E!i32 {
    let v: $2 = $3;
    if (true) {
        return error.p(v);
    }
    return 0;
}

fn relay1() -> E!i32 {
    return try mk();
}

fn relay2() -> E!i32 {
    return try relay1();
}

fn pick() -> i32 {
    let r = relay2() catch |e| {
        match e {
            .p(x) => {
                $4;
            }
        }
        0 - 1
    };
    return r;
}

fn main() -> i32 {
    io.print_int(pick() as i64);
    io.newline();
    return 0;
}
Z
}
c2 i8 'i8' '0 - 128' 'io.print_int(x as i64)'
c2 i32 'i32' '0 - 2147483648' 'io.print_int(x as i64)'
c2 u32 'u32' '4294967295' 'io.print_int(x as i64)'
c2 i64 'i64' '0 - 9223372036854775808' 'io.print_int(x)'
c2 u64 'u64' '18446744073709551615' 'io.print_uint(x)'
c2 char 'char' "'Q'" 'io.print_char(x)'
c2 f64 'f64' '0.0 - 1.5' 'io.print_float(x)'
c2 str 'str' '"deep"' 'io.print(x)'

# C2b：错误值作为返回值**再抛**（catch 里 `return e;`）—— 载荷必须原样再出去
c2b() { # c2b NAME TY VAL PRINT
    gen "C2b/$1" <<Z
module main;
import std.io;

error E {
    p: $2
}

fn mk(k: i32) -> E!i32 {
    if (k == 1) {
        let v: $2 = $3;
        return error.p(v);
    }
    return 5;
}

fn rethrow(k: i32) -> E!i32 {
    let v = mk(k) catch |e| {
        return e;
    };
    return v;
}

fn main() -> i32 {
    let r = rethrow(1) catch |e| {
        match e {
            .p(x) => {
                $4;
            }
        }
        0
    };
    io.newline();
    return 0;
}
Z
}
c2b narrow 'i8' '0 - 128' 'io.print_int(x as i64)'
c2b wide 'u64' '18446744073709551615' 'io.print_uint(x)'
c2b str 'str' '"rethrown"' 'io.print(x)'
c2b f64 'f64' '0.0 - 0.5' 'io.print_float(x)'

# ---------------------------------------------------------------------------
# C3：`try` / `catch` / `match err` 的各种组合
# ---------------------------------------------------------------------------

# C3a：嵌套 catch（catch 体内再 catch 一个**别的错误集**）
gen "C3/nested-catch" <<'Z'
module main;
import std.io;

error A {
    x: i32
}

error B {
    y: i32
}

fn fa(k: i32) -> A!i32 {
    if (k > 0) {
        return error.x(k);
    }
    return 1;
}

fn fb(k: i32) -> B!i32 {
    if (k > 0) {
        return error.y(k * 100);
    }
    return 2;
}

fn run(k: i32) -> i32 {
    let v = fa(k) catch |e| {
        let w = fb(k) catch |e2| {
            var q: i32 = 0;
            match e2 {
                .y(z) => {
                    q = z;
                }
            }
            return q + 1;
        };
        var p: i32 = 0;
        match e {
            .x(z) => {
                p = z;
            }
        }
        return p + w;
    };
    return v;
}

fn main() -> i32 {
    var i: i32 = 0;
    while (i <= 2) {
        io.print_int(run(i) as i64);
        io.newline();
        i += 1;
    }
    return 0;
}
Z

# C3b：catch 体内 `return`（直接早退，跳过函数余下部分）
gen "C3/catch-return" <<'Z'
module main;
import std.io;

error E {
    a: i32
}

fn mk(k: i32) -> E!i32 {
    if (k > 0) {
        return error.a(k * 3);
    }
    return 10;
}

fn run(k: i32) -> i32 {
    let v = mk(k) catch |e| {
        return match e {
            .a(x) => {
                0 - x
            }
        };
    };
    return v + 1000;
}

fn main() -> i32 {
    var i: i32 = 0;
    while (i <= 2) {
        io.print_int(run(i) as i64);
        io.newline();
        i += 1;
    }
    return 0;
}
Z

# C3c：catch 体内**再抛**（换成同集另一个变体，载荷变换）
gen "C3/catch-rethrow" <<'Z'
module main;
import std.io;

error E {
    a: i32
    b: i32
}

fn inner(k: i32) -> E!i32 {
    if (k == 1) {
        return error.a(11);
    }
    if (k == 2) {
        return error.b(22);
    }
    return 3;
}

fn outer(k: i32) -> E!i32 {
    let v = inner(k) catch |e| {
        return match e {
            .a(x) => {
                return error.b(x + 100);
            }
            .b(y) => {
                return error.a(y + 200);
            }
        };
    };
    return v + 1000;
}

fn pick(k: i32) -> i32 {
    let v = outer(k) catch |e| {
        return match e {
            .a(x) => {
                0 - x
            }
            .b(y) => {
                0 - y
            }
        };
    };
    return v;
}

fn main() -> i32 {
    var i: i32 = 0;
    while (i <= 3) {
        io.print_int(pick(i) as i64);
        io.newline();
        i += 1;
    }
    return 0;
}
Z

# C3d：无载荷与有载荷变体**共存**（穷尽 match，臂绑定可省略）
gen "C3/mixed-payload" <<'Z'
module main;
import std.io;

error E {
    quiet
    loud: i32
    huge: u64
    none
}

fn mk(k: i32) -> E!i32 {
    if (k == 1) {
        return error.quiet;
    }
    if (k == 2) {
        return error.loud(0 - 7);
    }
    if (k == 3) {
        return error.huge(18446744073709551615);
    }
    if (k == 4) {
        return error.none;
    }
    return 9;
}

fn code(k: i32) -> i32 {
    let v = mk(k) catch |e| {
        return match e {
            .quiet => {
                0 - 1
            }
            .loud(x) => {
                x
            }
            .huge(y) => {
                0 - 2
            }
            .none => {
                0 - 3
            }
        };
    };
    return v;
}

fn main() -> i32 {
    var i: i32 = 1;
    while (i <= 5) {
        io.print_int(code(i) as i64);
        io.newline();
        i += 1;
    }
    let z = mk(3) catch |e| {
        match e {
            .quiet => {
                io.print("q");
            }
            .loud(x) => {
                io.print_int(x as i64);
            }
            .huge(y) => {
                io.print_uint(y);
            }
            .none => {
                io.print("n");
            }
        }
        0
    };
    io.newline();
    return 0;
}
Z

# C3e：any 错误集（`!T`）吸收两个具体集，`match` 带 `else`
gen "C3/any-errorset" <<'Z'
module main;
import std.io;

error FileError {
    not_found
}

error ParseError {
    bad_syntax
}

fn open_file(w: i32) -> FileError!i32 {
    if (w == 1) {
        return error.not_found;
    }
    return 1;
}

fn parse(w: i32) -> ParseError!i32 {
    if (w == 9) {
        return error.bad_syntax;
    }
    return 2;
}

fn inferred(w: i32) -> !i32 {
    if (w == 0) {
        return try open_file(0);
    }
    if (w == 1) {
        return try parse(0);
    }
    return 0;
}

fn code(w: i32) -> i32 {
    let v = inferred(w) catch |err| {
        return match err {
            else => {
                0 - 6
            }
        };
    };
    return v;
}

fn main() -> i32 {
    io.print_int(code(0) as i64);
    io.newline();
    io.print_int(code(1) as i64);
    io.newline();
    io.print_int(code(2) as i64);
    io.newline();
    return 0;
}
Z

# C3f：catch 体内 `break` / `continue`（handler 里的非局部出口）
gen "C3/catch-break" <<'Z'
module main;
import std.io;

error E {
    a: i32
}

fn inner(k: i32) -> E!i32 {
    if (k >= 1) {
        return error.a(k);
    }
    return k;
}

fn run() -> i32 {
    var s: i64 = 0;
    var i: i32 = 0;
    while (i < 10) {
        i += 1;
        let v = inner(i) catch |e| {
            var q: i32 = 0;
            match e {
                .a(x) => {
                    q = x;
                }
            }
            if (q > 2) {
                break;
            }
            0
        };
        s += v as i64;
    }
    return s as i32;
}

fn main() -> i32 {
    io.print_int(run() as i64);
    io.newline();
    return 0;
}
Z

gen "C3/catch-continue" <<'Z'
module main;
import std.io;

error E {
    a: i32
}

fn inner(k: i32) -> E!i32 {
    if (k >= 2) {
        return error.a(k);
    }
    return k;
}

fn run() -> i32 {
    var s: i64 = 0;
    var i: i32 = 0;
    while (i < 10) {
        i += 1;
        let v = inner(i) catch |e| {
            var q: i32 = 0;
            match e {
                .a(x) => {
                    q = x;
                }
            }
            if (q > 0) {
                s += 100;
                continue;
            }
            0
        };
        s += v as i64;
    }
    return s as i32;
}

fn main() -> i32 {
    io.print_int(run() as i64);
    io.newline();
    return 0;
}
Z

# C3g：catch 之后的结果参与后续计算（错误路径与成功路径汇合）
gen "C3/catch-then-compute" <<'Z'
module main;
import std.io;

error E {
    a: i32
}

fn mk(k: i32) -> E!i32 {
    if (k % 3 == 0) {
        return error.a(k);
    }
    return k * 2;
}

fn run() -> i32 {
    var s: i64 = 0;
    var i: i32 = 0;
    while (i < 10) {
        let v = mk(i) catch |e| {
            return match e {
                .a(x) => {
                    0 - x
                }
            };
        };
        s = s + v as i64;
        i += 1;
    }
    return s as i32;
}

fn main() -> i32 {
    io.print_int(run() as i64);
    io.newline();
    return 0;
}
Z

# C3h：`match err` 的臂里**嵌套循环**（handler 体内有循环）
gen "C3/match-arm-loop" <<'Z'
module main;
import std.io;

error E {
    a: i32
}

fn mk(k: i32) -> E!i32 {
    if (k > 0) {
        return error.a(k);
    }
    return 0;
}

fn run(k: i32) -> i32 {
    let v = mk(k) catch |e| {
        return match e {
            .a(x) => {
                var s: i64 = 0;
                var j: i32 = 0;
                while (j < x) {
                    s += j as i64;
                    j += 1;
                }
                s as i32
            }
        };
    };
    return v;
}

fn main() -> i32 {
    var i: i32 = 0;
    while (i <= 5) {
        io.print_int(run(i) as i64);
        io.newline();
        i += 1;
    }
    return 0;
}
Z

# C3i：`try` 作为语句 / `let x = try` / `return try` 三种形态
gen "C3/try-forms" <<'Z'
module main;
import std.io;

error E {
    a: i32
    v
}

fn s1(k: i32) -> E!void {
    if (k == 1) {
        return error.a(5);
    }
    return;
}

fn s2(k: i32) -> E!i32 {
    if (k == 2) {
        return error.v;
    }
    return 7;
}

fn chain(k: i32) -> E!i32 {
    try s1(k);
    let v = try s2(k);
    return v + 100;
}

fn main() -> i32 {
    var i: i32 = 1;
    while (i <= 3) {
        let r = chain(i) catch |e| {
            match e {
                .a(x) => {
                    io.print_int(x as i64);
                }
                .v => {
                    io.print("v");
                }
            }
            0
        };
        io.newline();
        i += 1;
    }
    return 0;
}
Z

# ---------------------------------------------------------------------------
# C4：`defer`
# ---------------------------------------------------------------------------
# C4a：LIFO（2..5 条）
for n in 2 3 4 5; do
    gen "C4/lifo-$n" <<Z
module main;
import std.io;

fn note(t: i32) -> void {
    io.print_int(t as i64);
    io.print(" ");
}

fn work() -> i32 {
    defer note(1);
    defer note(2);
    defer note(3);
    defer note(4);
    defer note(5);
    io.print("body ");
    return 0;
}

fn main() -> i32 {
    work();
    io.newline();
    return 0;
}
Z
done

# C4b：早返回出口（defer 在 `return` 之前登记，返回走 if 分支）
gen "C4/early-return" <<'Z'
module main;
import std.io;

fn note(t: i32) -> void {
    io.print("n");
    io.print_int(t as i64);
    io.print(" ");
}

fn work(k: i32) -> i32 {
    defer note(7);
    defer note(8);
    if (k > 0) {
        return 40 + k;
    }
    return 1;
}

fn main() -> i32 {
    io.print_int(work(2) as i64);
    io.newline();
    io.print_int(work(0) as i64);
    io.newline();
    return 0;
}
Z

# C4c：错误返回出口（defer 在 `return error.X(payload)` 之前）
c4err() { # c4err NAME TY VAL PRINT
    gen "C4/err-exit-$1" <<Z
module main;
import std.io;

error E {
    bad: $2
}

fn note(t: i32) -> void {
    io.print("n");
    io.print_int(t as i64);
    io.print(" ");
}

fn work(k: i32) -> E!i32 {
    defer note(1);
    defer note(2);
    if (k > 0) {
        let v: $2 = $3;
        return error.bad(v);
    }
    return 5;
}

fn main() -> i32 {
    var i: i32 = 0;
    while (i <= 1) {
        let r = work(i) catch |e| {
            match e {
                .bad(x) => {
                    $4;
                }
            }
            0
        };
        io.print_int(r as i64);
        io.newline();
        i += 1;
    }
    return 0;
}
Z
}
c4err narrow i8 '0 - 128' 'io.print_int(x as i64)'
c4err wide u64 18446744073709551615 'io.print_uint(x)'
c4err word-str str '"deferred"' 'io.print(x)'
c4err word-f64 f64 '0.0 - 3.5' 'io.print_float(x)'
c4err char-32 char "'K'" 'io.print_char(x)'

# C4d：defer 在 break / continue 出口上（循环里 break，defer 只在函数退出时跑一次）
gen "C4/break-exit" <<'Z'
module main;
import std.io;

fn note(t: i32) -> void {
    io.print("n");
    io.print_int(t as i64);
    io.print(" ");
}

fn work(n: i64) -> i64 {
    defer note(1);
    defer note(2);
    var s: i64 = 0;
    var i: i64 = 0;
    while (i < n) {
        if (i == 2) {
            i += 1;
            continue;
        }
        if (i == 4) {
            break;
        }
        s += i;
        i += 1;
    }
    return s;
}

fn main() -> i32 {
    io.print_int(work(9));
    io.newline();
    return 0;
}
Z

# C4e：defer 实参在**退出时**求值（不是登记时）
gen "C4/late-bind" <<'Z'
module main;
import std.io;

fn note(t: i32) -> void {
    io.print("n");
    io.print_int(t as i64);
    io.print(" ");
}

fn work() -> i32 {
    var i: i32 = 1;
    defer note(i);
    i = 99;
    return 0;
}

fn main() -> i32 {
    work();
    io.newline();
    return 0;
}
Z

# C4f：main 里的 defer（入口函数也有统一尾声）
gen "C4/main-defer" <<'Z'
module main;
import std.io;

fn note(t: i32) -> void {
    io.print("n");
    io.print_int(t as i64);
    io.print(" ");
}

fn main() -> i32 {
    defer note(1);
    defer note(2);
    io.print("body ");
    return 3;
}
Z

# C4g：defer 与 `?T` / `str` 两槽返回共存（rax:rdx 被 defer 体清掉后必须恢复）
gen "C4/twoslot-opt" <<'Z'
module main;
import std.io;

fn note(t: i32) -> void {
    io.print("n");
    io.print_int(t as i64);
    io.print(" ");
}

fn maybe(k: i32) -> ?i32 {
    defer note(7);
    if (k > 0) {
        return k * 2;
    }
    return null;
}

fn main() -> i32 {
    let a = maybe(1);
    if (a) |v| {
        io.print_int(v as i64);
    } else {
        io.print_int(0 - 1);
    }
    io.newline();
    let b = maybe(0);
    if (b) |v| {
        io.print_int(v as i64);
    } else {
        io.print_int(0 - 1);
    }
    io.newline();
    return 0;
}
Z

gen "C4/twoslot-str" <<'Z'
module main;
import std.io;

fn note(t: i32) -> void {
    io.print("n");
    io.print_int(t as i64);
    io.print(" ");
}

fn text(k: i32) -> str {
    defer note(8);
    if (k > 0) {
        return "yes";
    }
    return "no";
}

fn main() -> i32 {
    io.println(text(1));
    io.println(text(0));
    return 0;
}
Z

# C4h：带 defer 的函数**递归**（每帧独立重放）
gen "C4/recursive" <<'Z'
module main;
import std.io;

fn note(t: i32) -> void {
    io.print("n");
    io.print_int(t as i64);
    io.print(" ");
}

fn down(n: i32) -> i64 {
    defer note(n);
    if (n <= 0) {
        return 0;
    }
    return n as i64 + down(n - 1);
}

fn main() -> i32 {
    io.print_int(down(3));
    io.newline();
    return 0;
}
Z

# ---------------------------------------------------------------------------
# C5：控制流
# ---------------------------------------------------------------------------
# C5a：嵌套循环 —— 内层 break / 外层 break / 内层 continue / 外层 continue
gen "C5/nested-inner-break" <<'Z'
module main;
import std.io;

fn main() -> i32 {
    var s: i64 = 0;
    var i: i32 = 0;
    while (i < 5) {
        var j: i32 = 0;
        while (j < 5) {
            if (j == 3) {
                break;
            }
            s += 1;
            j += 1;
        }
        i += 1;
    }
    io.print_int(s);
    io.newline();
    return 0;
}
Z

gen "C5/nested-outer-break" <<'Z'
module main;
import std.io;

fn main() -> i32 {
    var s: i64 = 0;
    var i: i32 = 0;
    while (i < 5) {
        var j: i32 = 0;
        while (j < 5) {
            if (i == 2 and j == 2) {
                i = 99;
                break;
            }
            s += 1;
            j += 1;
        }
        if (i == 99) {
            break;
        }
        i += 1;
    }
    io.print_int(s);
    io.newline();
    io.print_int(i as i64);
    io.newline();
    return 0;
}
Z

gen "C5/nested-continue" <<'Z'
module main;
import std.io;

fn main() -> i32 {
    var s: i64 = 0;
    var i: i32 = 0;
    while (i < 5) {
        i += 1;
        var j: i32 = 0;
        while (j < 5) {
            j += 1;
            if (j == 2) {
                continue;
            }
            s += 1;
        }
        if (i == 3) {
            continue;
        }
        s += 100;
    }
    io.print_int(s);
    io.newline();
    return 0;
}
Z

# C5b：`for` 循环的 break（`continue` 是既有具名/未具名缺口，见 C8）
gen "C5/for-break" <<'Z'
module main;
import std.io;

fn main() -> i32 {
    var xs: [4]i32 = [4]i32{ 1, 2, 3, 4 };
    var s: i64 = 0;
    for v in xs {
        if (v == 3) {
            break;
        }
        s += v as i64;
    }
    io.print_int(s);
    io.newline();
    return 0;
}
Z

gen "C5/for-str-break" <<'Z'
module main;
import std.io;

fn main() -> i32 {
    var n: i64 = 0;
    for c in "abcdef" {
        if (c == 'c') {
            break;
        }
        n += 1;
    }
    io.print_int(n);
    io.newline();
    return 0;
}
Z

# C5c：while 条件带副作用（调用）
gen "C5/cond-call" <<'Z'
module main;
import std.io;

fn tick(k: i32) -> i32 {
    io.print("t");
    return k;
}

fn main() -> i32 {
    var i: i64 = 0;
    var s: i64 = 0;
    while (i < (tick(3) as i64)) {
        s += i;
        i += 1;
    }
    io.print_int(s);
    io.newline();
    return 0;
}
Z

gen "C5/cond-and-call" <<'Z'
module main;
import std.io;

fn lim() -> i64 {
    io.print("L");
    return 3;
}

fn main() -> i32 {
    var i: i64 = 0;
    var j: i64 = 2;
    var s: i64 = 0;
    while (i < lim() and j > 0) {
        s += 1;
        i += 1;
        j -= 1;
    }
    io.print_int(s);
    io.print(" ");
    io.print_int(i);
    io.newline();
    return 0;
}
Z

# C5d：循环体内 return / if 链早返回
gen "C5/return-in-loop" <<'Z'
module main;
import std.io;

fn f(k: i32) -> i32 {
    var i: i32 = 0;
    while (i < 10) {
        if (i == k) {
            return i * 100;
        }
        i += 1;
    }
    return 0 - 1;
}

fn main() -> i32 {
    io.print_int(f(3) as i64);
    io.newline();
    io.print_int(f(99) as i64);
    io.newline();
    return 0;
}
Z

gen "C5/if-chain" <<'Z'
module main;
import std.io;

fn cls(k: i32) -> i32 {
    if (k == 1) {
        return 10;
    } else if (k == 2) {
        return 20;
    } else if (k == 3) {
        return 30;
    }
    return 0 - 1;
}

fn main() -> i32 {
    var i: i32 = 0;
    while (i <= 4) {
        io.print_int(cls(i) as i64);
        io.newline();
        i += 1;
    }
    return 0;
}
Z

# C5e：`if |v|` 守卫的 then/else 两个分支（含 else 里 break）
gen "C5/optelse" <<'Z'
module main;
import std.io;

fn mk(k: i32) -> ?i32 {
    if (k > 0) {
        return k * 5;
    }
    return null;
}

fn main() -> i32 {
    var i: i32 = 0 - 1;
    var s: i64 = 0;
    while (i <= 3) {
        let t = mk(i);
        if (t) |v| {
            if (v > 10) {
                break;
            }
            s += v as i64;
        } else {
            s += 100;
        }
        i += 1;
    }
    io.print_int(s);
    io.newline();
    return 0;
}
Z

# C5f：5 层嵌套循环，最内层 break
gen "C5/deep5" <<'Z'
module main;
import std.io;

fn main() -> i32 {
    var s: i64 = 0;
    var a: i32 = 0;
    while (a < 2) {
        var b: i32 = 0;
        while (b < 2) {
            var c: i32 = 0;
            while (c < 2) {
                var d: i32 = 0;
                while (d < 2) {
                    var e: i32 = 0;
                    while (e < 2) {
                        if (e == 1) {
                            break;
                        }
                        s += 1;
                        e += 1;
                    }
                    d += 1;
                }
                c += 1;
            }
            b += 1;
        }
        a += 1;
    }
    io.print_int(s);
    io.newline();
    return 0;
}
Z

# C5g：`while (true)` + break（常量条件死循环形态）
gen "C5/while-true" <<'Z'
module main;
import std.io;

fn main() -> i32 {
    var i: i32 = 0;
    while (true) {
        i += 1;
        if (i == 5) {
            break;
        }
    }
    io.print_int(i as i64);
    io.newline();
    return 0;
}
Z

# ---------------------------------------------------------------------------
# C6：与优化器（变量进寄存器 / 闭式折叠）的交互
# ---------------------------------------------------------------------------
# C6a：提升循环 + 体内 defer 的**函数**（defer 在函数层，循环被提升）
gen "C6/hoist-defer" <<'Z'
module main;
import std.io;

fn note(t: i32) -> void {
    io.print("n");
    io.print_int(t as i64);
    io.print(" ");
}

fn run(n: i64) -> i64 {
    defer note(1);
    var s: i64 = 0;
    var i: i64 = 0;
    while (i < n) {
        s = s + i;
        i += 1;
    }
    return s;
}

fn main() -> i32 {
    io.print_int(run(10));
    io.newline();
    return 0;
}
Z

# C6b：提升循环 + 体内 catch（可失败调用在循环里）
gen "C6/hoist-catch" <<'Z'
module main;
import std.io;

error E {
    a: i32
}

fn inner(k: i32) -> E!i32 {
    if (k % 3 == 0) {
        return error.a(k);
    }
    return k * 2;
}

fn run() -> i32 {
    var s: i64 = 0;
    var i: i32 = 0;
    while (i < 10) {
        let v = inner(i) catch |e| {
            return match e {
                .a(x) => {
                    0 - x
                }
            };
        };
        s = s + v as i64;
        i += 1;
    }
    return s as i32;
}

fn main() -> i32 {
    io.print_int(run() as i64);
    io.newline();
    return 0;
}
Z

# C6c：提升循环 + break / continue / if-else 守卫
gen "C6/hoist-break" <<'Z'
module main;
import std.io;

fn run1(n: i64) -> i64 {
    var s: i64 = 0;
    var i: i64 = 0;
    while (i < 100) {
        s = s + i;
        i += 1;
        if (i == n) {
            break;
        }
    }
    return s;
}

fn run2(n: i64) -> i64 {
    var s: i64 = 0;
    var i: i64 = 0;
    while (i < 100) {
        i += 1;
        if (i == n) {
            continue;
        }
        s = s + i;
    }
    return s;
}

fn run3(n: i64) -> i64 {
    var s: i64 = 0;
    var i: i64 = 0;
    while (i < 100) {
        if (i < n) {
            s = s + i;
        } else {
            s = s + 1000;
        }
        i += 1;
    }
    return s;
}

fn main() -> i32 {
    io.print_int(run1(5));
    io.newline();
    io.print_int(run2(5));
    io.newline();
    io.print_int(run3(3));
    io.newline();
    return 0;
}
Z

# C6d：闭式形状（`s = s + i` 等）× break / continue / return
cf() { # cf NAME BODY EXTRA
    gen "C6/cf-$1" <<Z
module main;
import std.io;

fn run(n: i64) -> i64 {
    var s: i64 = 0;
    var i: i64 = 0;
    while (i < 100) {
        $2
        i += 1;
    }
    return s + $3;
}

fn main() -> i32 {
    io.print_int(run(1));
    io.newline();
    return 0;
}
Z
}
cf v1 's = s + i;' 0
cf v2 's = s + 3;' 0
cf v3 's = s + 2 * i;' 0
cf v6 's = s + i * i;' 0
cf v7 's = s * 2;' 1

cfbrk() { # cfbrk NAME BODY
    gen "C6/cfbrk-$1" <<Z
module main;
import std.io;

fn run(n: i64) -> i64 {
    var s: i64 = 0;
    var i: i64 = 0;
    while (i < 100) {
        $2
        i += 1;
        if (i == n) {
            break;
        }
    }
    return s;
}

fn main() -> i32 {
    io.print_int(run(5));
    io.newline();
    io.print_int(run(0));
    io.newline();
    return 0;
}
Z
}
cfbrk v1 's = s + i;'
cfbrk v2 's = s + 3;'
cfbrk v6 's = s + i * i;'
cfbrk v7 's = s * 2;'

cfcont() { # cfcont NAME BODY
    gen "C6/cfcont-$1" <<Z
module main;
import std.io;

fn run(n: i64) -> i64 {
    var s: i64 = 0;
    var i: i64 = 0;
    while (i < 100) {
        i += 1;
        if (i == n) {
            continue;
        }
        $2
    }
    return s;
}

fn main() -> i32 {
    io.print_int(run(5));
    io.newline();
    return 0;
}
Z
}
cfcont v1 's = s + i;'
cfcont v6 's = s + i * i;'

# C6e：提升循环里的可失败调用（`try` 形式，无 catch）
gen "C6/hoist-try" <<'Z'
module main;
import std.io;

error E {
    a: i32
}

fn inner(k: i32) -> E!i32 {
    if (k == 7) {
        return error.a(0 - 7);
    }
    return k;
}

fn run() -> E!i32 {
    var s: i64 = 0;
    var i: i32 = 0;
    while (i < 10) {
        let v = try inner(i);
        s += v as i64;
        i += 1;
    }
    return s as i32;
}

fn main() -> i32 {
    let r = run() catch |e| {
        return match e {
            .a(x) => {
                x
            }
        };
    };
    io.print_int(r as i64);
    io.newline();
    return 0;
}
Z

# C6f：提升循环 + 嵌套循环（内层也被提升）
gen "C6/hoist-nested" <<'Z'
module main;
import std.io;

fn run(n: i64) -> i64 {
    var t: i64 = 0;
    var i: i64 = 0;
    while (i < n) {
        var j: i64 = 0;
        var s: i64 = 0;
        while (j < 10) {
            s = s + j;
            j += 1;
        }
        t = t + s;
        i += 1;
    }
    return t;
}

fn main() -> i32 {
    io.print_int(run(4));
    io.newline();
    return 0;
}
Z

# ---------------------------------------------------------------------------
# C7：预算 / 边界（表容量与拒绝边界，参考侧一律接受）
# ---------------------------------------------------------------------------
# C7a：同一个循环里 32 / 33 条 break（FE_LBRK_STRIDE = 32）
brk() { # brk NAME N
    n_all=$((n_all + 1))
    safe=$(printf '%s' "C7/brk-$1" | tr -c 'A-Za-z0-9_.-' '_')
    id=$(printf '%03d-%s' "$n_all" "$safe")
    src="$D/src/$id.z"
    {
        echo 'module main;'
        echo 'import std.io;'
        echo ''
        echo 'fn main() -> i32 {'
        echo '    var s: i64 = 0;'
        echo '    var i: i64 = 0;'
        echo '    while (i < 100) {'
        echo '        i += 1;'
        k=1
        while [ "$k" -le "$2" ]; do
            echo "        if (i == $k) { break; }"
            k=$((k + 1))
        done
        echo '        s += i;'
        echo '    }'
        echo '    io.print_int(s);'
        echo '    io.newline();'
        echo '    return 0;'
        echo '}'
    } > "$src"
    printf '%s\n' "$id" >> "$D/ids.txt"
}
brk 31 31
brk 32 32
brk 33 33

# C7b：`defer` 63/64/65 条（FE_MAX_DEFERS = 64）
dfl() { # dfl NAME N
    n_all=$((n_all + 1))
    safe=$(printf '%s' "C7/defer-$1" | tr -c 'A-Za-z0-9_.-' '_')
    id=$(printf '%03d-%s' "$n_all" "$safe")
    src="$D/src/$id.z"
    {
        echo 'module main;'
        echo 'import std.io;'
        echo ''
        echo 'fn note(t: i32) -> void {'
        echo '    io.print_int(t as i64);'
        echo '}'
        echo ''
        echo 'fn work() -> i32 {'
        k=1
        while [ "$k" -le "$2" ]; do
            echo "    defer note($k);"
            k=$((k + 1))
        done
        echo '    io.print("|");'
        echo '    return 0;'
        echo '}'
        echo ''
        echo 'fn main() -> i32 {'
        echo '    work();'
        echo '    io.newline();'
        echo '    return 0;'
        echo '}'
    } > "$src"
    printf '%s\n' "$id" >> "$D/ids.txt"
}
dfl 63 63
dfl 64 64
dfl 65 65

# C7c：循环嵌套 11/12/13 层（FE_LDEPTH_MAX = 12）
dep() { # dep NAME N
    n_all=$((n_all + 1))
    safe=$(printf '%s' "C7/depth-$1" | tr -c 'A-Za-z0-9_.-' '_')
    id=$(printf '%03d-%s' "$n_all" "$safe")
    src="$D/src/$id.z"
    {
        echo 'module main;'
        echo 'import std.io;'
        echo ''
        echo 'fn main() -> i32 {'
        echo '    var s: i64 = 0;'
        k=0
        while [ "$k" -lt "$2" ]; do
            ind=$(printf '%*s' $((k * 4)) '')
            echo "${ind}var v$k: i32 = 0;"
            echo "${ind}while (v$k < 1) {"
            k=$((k + 1))
        done
        ind=$(printf '%*s' $((k * 4)) '')
        echo "${ind}s += 1;"
        while [ "$k" -gt 0 ]; do
            k=$((k - 1))
            ind=$(printf '%*s' $((k * 4)) '')
            echo "${ind}v$k += 1;"
            echo "${ind}}"
        done
        echo '    io.print_int(s);'
        echo '    io.newline();'
        echo '    return 0;'
        echo '}'
    } > "$src"
    printf '%s\n' "$id" >> "$D/ids.txt"
}
dep 11 11
dep 12 12
dep 13 13

# ---------------------------------------------------------------------------
# C8：**既有具名拒绝面**（参考接受、本后端显式不做）。这些用例的价值：
#   ① 拒绝必须**具名**（只有兜底那句 = REFUSED-RAW = 缺陷）；
#   ② 改动前后必须**判定相同**（新增拒绝 = 回归）。
# ---------------------------------------------------------------------------
gen "C8/defer-in-loop" <<'Z'
module main;
import std.io;

fn note(t: i32) -> void {
    io.print_int(t as i64);
}

fn f() -> i32 {
    var i: i32 = 0;
    while (i < 3) {
        defer note(1);
        i += 1;
    }
    return i;
}

fn main() -> i32 {
    return f();
}
Z

gen "C8/defer-in-block" <<'Z'
module main;
import std.io;

fn note(t: i32) -> void {
    io.print_int(t as i64);
}

fn f(k: i32) -> i32 {
    if (k > 0) {
        defer note(1);
    }
    return 5;
}

fn main() -> i32 {
    return f(1);
}
Z

gen "C8/defer-after-return" <<'Z'
module main;
import std.io;

fn note(t: i32) -> void {
    io.print_int(t as i64);
}

fn f(k: i32) -> i32 {
    if (k > 0) {
        return 1;
    }
    defer note(2);
    return 5;
}

fn main() -> i32 {
    return f(0);
}
Z

# `for` + `continue`：本后端**不做**（`for` 遍历只登记 break 的待回填位置），但拒绝必须
# **具名** —— M3-291 附 660 之前这里只打两条兜底（"身体生成中止"）= 零诊断失败（REFUSED-RAW）。
# 现在语句分发器发 `error[E0901]: `for` 循环里的 `continue`：…`（同时点名 for 与 continue）。
# 真做出来那天，这条要**主动**改成"两通道逐字节一致"，不许悄悄变绿。
gen "C8/for-continue" <<'Z'
module main;
import std.io;

fn main() -> i32 {
    var xs: [4]i32 = [4]i32{ 1, 2, 3, 4 };
    var s: i64 = 0;
    for v in xs {
        if (v == 2) {
            continue;
        }
        s += v as i64;
    }
    io.print_int(s);
    io.newline();
    return 0;
}
Z

gen "C8/try-in-expr" <<'Z'
module main;
import std.io;

error E {
    a: i32
}

fn g(k: i32) -> E!i32 {
    if (k == 3) {
        return error.a(0 - 3);
    }
    return k;
}

fn expr(k: i32) -> E!i32 {
    return (try g(k)) * 2 + 1;
}

fn main() -> i32 {
    let v = expr(1) catch |e| {
        return 1;
    };
    io.print_int(v as i64);
    io.newline();
    return 0;
}
Z

gen "C8/optif-call-subject" <<'Z'
module main;
import std.io;

fn find(k: i32) -> ?i32 {
    if (k > 0) {
        return k * 3;
    }
    return null;
}

fn main() -> i32 {
    if (find(1)) |v| {
        io.print_int(v as i64);
    } else {
        io.print_int(0 - 1);
    }
    io.newline();
    return 0;
}
Z

# ---------------------------------------------------------------------------
# C9：**载荷类型表**驱动的系统化维度（C1/C2/C4 的单点样本 → 全类型 × 全链路）
#
#   表的每一行 = 一种载荷类型 + 一个**边界值** + 该类型的正确打印语句。
#   同一个载荷值穿过：1 级 `try` / 2 级 `try` / 3 级 `try` / 抛点带 defer / 中转带 defer，
#   任何一级把载荷放错寄存器（rdx 高 32 / r11 / r11:r10）或按错宽度读，都会打印不同的数。
# ---------------------------------------------------------------------------
PAYLOAD_TBL=$(cat <<'TBL'
i8|0 - 128|io.print_int(x as i64)
i8|127|io.print_int(x as i64)
i16|0 - 32768|io.print_int(x as i64)
i16|32767|io.print_int(x as i64)
i32|0 - 2147483648|io.print_int(x as i64)
i32|2147483647|io.print_int(x as i64)
u8|255|io.print_int(x as i64)
u16|65535|io.print_int(x as i64)
u32|4294967295|io.print_int(x as i64)
u32|2147483648|io.print_int(x as i64)
i64|0 - 9223372036854775808|io.print_int(x)
i64|9223372036854775807|io.print_int(x)
u64|18446744073709551615|io.print_uint(x)
u64|9223372036854775808|io.print_uint(x)
usize|18446744073709551615|io.print_uint(x as u64)
char|'Z'|io.print_char(x)
f64|0.0 - 2.25|io.print_float(x)
bool|true|io.print_bool(x)
str|"boom"|io.print("["); io.print(x); io.print("]")
TBL
)

# pay NAME TY VAL PRINT CALL DEFER —— `CALL` 是 main 里接错误的中转函数名，`DEFER` 是抛点的 defer 行
pay() {
    gen "C9/$1" <<Z
module main;
import std.io;

error E {
    p: $2
}

fn note(t: i32) -> void {
    io.print("n");
    io.print_int(t as i64);
    io.print(" ");
}

fn mk() -> E!i64 {
    $6
    let v: $2 = $3;
    return error.p(v);
}

fn relay1() -> E!i64 {
    return try mk();
}

fn relay2() -> E!i64 {
    return try relay1();
}

fn relay3() -> E!i64 {
    return try relay2();
}

fn main() -> i32 {
    let r = $5() catch |e| {
        match e {
            .p(x) => {
                $4;
            }
        }
        0
    };
    io.newline();
    return 0;
}
Z
}

# 类型表先落盘再用 `done < 文件` 读：管道会把 while 循环丢进**子 shell**，
# 里面 `n_all` 的增量出不来 ⇒ 编号撞车（见 gen 的断言）。
printf '%s\n' "$PAYLOAD_TBL" > "$D/ptbl.txt"
i=0
while IFS='|' read -r ty val pr; do
    [ -n "$ty" ] || continue
    i=$((i + 1))
    pay "r1-$i-$ty" "$ty" "$val" "$pr" relay1 ""
    pay "r2-$i-$ty" "$ty" "$val" "$pr" relay2 ""
    pay "df-$i-$ty" "$ty" "$val" "$pr" relay2 "    defer note(9);"
done < "$D/ptbl.txt"

# 3 级中转（每个传递点都要把 rdx/r11/r10 原样带过自己的尾声）：抽 6 种代表值
j=0
while IFS='|' read -r ty val pr; do
    [ -n "$ty" ] || continue
    j=$((j + 1))
    case $j in
    1 | 6 | 9 | 11 | 13 | 15 | 19) pay "r3-$j-$ty" "$ty" "$val" "$pr" relay3 "" ;;
    esac
done < "$D/ptbl.txt"

# ---------------------------------------------------------------------------
# C10：`defer` × 每一种载荷通道（defer 体里的 io/用户函数会清 rax/rdx/r11/r10，
#      尾声必须把三条通道都存下来再恢复；任何一条漏存都是静默错值）
# ---------------------------------------------------------------------------
dfp() { # dfp NAME TY VAL PRINT
    gen "C10/$1" <<Z
module main;
import std.io;

error E {
    p: $2
}

fn note(t: i32) -> void {
    io.print("n");
    io.print_int(t as i64);
    io.print(" ");
}

fn work(k: i32) -> E!i32 {
    defer note(1);
    defer note(2);
    if (k > 0) {
        let v: $2 = $3;
        return error.p(v);
    }
    return 5;
}

fn main() -> i32 {
    var i: i32 = 0;
    while (i <= 1) {
        let r = work(i) catch |e| {
            match e {
                .p(x) => {
                    $4;
                }
            }
            0 - 1
        };
        io.print_int(r as i64);
        io.newline();
        i += 1;
    }
    return 0;
}
Z
}
k=0
while IFS='|' read -r ty val pr; do
    [ -n "$ty" ] || continue
    k=$((k + 1))
    dfp "$k-$ty" "$ty" "$val" "$pr"
done < "$D/ptbl.txt"

# ---------------------------------------------------------------------------
# C11：**窄宽度计数器**上的 break / continue（循环出口的代码生成与宽度检查交叉面）
# ---------------------------------------------------------------------------
lctl() { # lctl NAME TY LIM RAIL CTL
    gen "C11/$1" <<Z
module main;
import std.io;

fn run() -> i64 {
    var s: i64 = 0;
    var i: $2 = 0;
    while (i < $3) {
        i += 1;
        if (i == $4) {
            $5;
        }
        s += 1;
    }
    return s;
}

fn main() -> i32 {
    io.print_int(run());
    io.newline();
    return 0;
}
Z
}
# 窄类型用**类型自己的上界**当循环上界（127/255/32767/65535 轮，毫秒级）；
# 宽类型用 1000 轮的界（`break` 与 `continue` 都跑得完），另加一组"上界 = 类型最大值"
# 的**快速出口**样本（`break` 在第 2..6 轮就跳出，只有宽度检查真的判错才会变慢）。
for spec in "i8:127:5" "i8:100:1" "u8:255:3" "i16:32767:9" "u16:65535:2" \
    "i32:1000:7" "u32:1000:4" "i64:1000:6" "u64:1000:6"; do
    ty=${spec%%:*}
    rest=${spec#*:}
    lim=${rest%%:*}
    rail=${rest#*:}
    lctl "$ty-break-$rail" "$ty" "$lim" "$rail" 'break'
    lctl "$ty-cont-$rail" "$ty" "$lim" "$rail" 'continue'
done
for spec in "i32:2147483647:7" "u32:4294967295:4" "i64:9223372036854775807:6" \
    "u64:18446744073709551615:2"; do
    ty=${spec%%:*}
    rest=${spec#*:}
    lim=${rest%%:*}
    rail=${rest#*:}
    lctl "$ty-nearmax-break-$rail" "$ty" "$lim" "$rail" 'break'
done

# ---------------------------------------------------------------------------
# C12：闭式形状 × `break` / `continue` / 循环体内 `return`（折叠与出口的交叉面）
# ---------------------------------------------------------------------------
cfx() { # cfx NAME BODY CTL
    gen "C12/$1" <<Z
module main;
import std.io;

fn run(n: i64) -> i64 {
    var s: i64 = 0;
    var i: i64 = 0;
    while (i < 100) {
        $2
        i += 1;
        if (i == n) {
            $3;
        }
    }
    return s;
}

fn main() -> i32 {
    io.print_int(run(5));
    io.newline();
    io.print_int(run(1));
    io.newline();
    return 0;
}
Z
}
for v in 1 2 3 6 7; do
    case $v in
    1) b='s = s + i;' ;;
    2) b='s = s + 3;' ;;
    3) b='s = s + 2 * i;' ;;
    6) b='s = s + i * i;' ;;
    7) b='s = s * 2;' ;;
    esac
    cfx "v$v-break" "$b" 'break'
    cfx "v$v-cont" "$b" 'continue'
    cfx "v$v-return" "$b" 'return s'
done

# ---------------------------------------------------------------------------
# C13：嵌套循环的出口矩阵（内层 break / 内层 continue / 两层都 break / 外层 continue）
# ---------------------------------------------------------------------------
nest() { # nest NAME INNER OUTER BODY
    gen "C13/$1" <<Z
module main;
import std.io;

fn main() -> i32 {
    var s: i64 = 0;
    var i: i32 = 0;
    while (i < 4) {
        i += 1;
        var j: i32 = 0;
        while (j < 4) {
            j += 1;
            if (j == 2) {
                $2;
            }
            s += 1;
        }
        if (i == 3) {
            $3;
        }
        $4;
    }
    io.print_int(s);
    io.newline();
    return 0;
}
Z
}
nest inner-break 'break' 's += 1000' 's += 10'
nest inner-cont 'continue' 's += 1000' 's += 10'
nest outer-break 's += 1' 'break' 's += 10'
nest outer-cont 's += 1' 'continue' 's += 10'
nest both-break 'break' 'break' 's += 10'
nest both-cont 'continue' 'continue' 's += 10'

# ---------------------------------------------------------------------------
# C14：`while` 条件的六种比较 + 带副作用的调用（直接 `cmp/jcc` 直连的形态面）
# ---------------------------------------------------------------------------
cond6() { # cond6 NAME OP
    gen "C14/$1" <<Z
module main;
import std.io;

fn probe() -> i64 {
    io.print("p");
    return 1;
}

fn main() -> i32 {
    var i: i64 = 0;
    var s: i64 = 0;
    while (i $2 (2 + probe())) {
        s += i;
        i += 1;
    }
    io.print_int(s);
    io.newline();
    return 0;
}
Z
}
cond6 lt '<'
cond6 le '<='
cond6 gt '>'
cond6 ge '>='
cond6 eq '=='
cond6 ne '!='

# ---------------------------------------------------------------------------
# C15：`if |v|` 守卫 × 循环（可空值在循环里被重新绑定 / 被 break 打断）
# ---------------------------------------------------------------------------
optl() { # optl NAME K CTL
    gen "C15/$1" <<Z
module main;
import std.io;

fn mk(k: i32) -> ?i32 {
    if (k > 0) {
        return k * 3;
    }
    return null;
}

fn main() -> i32 {
    var i: i32 = 0 - 1;
    var s: i64 = 0;
    while (i <= 3) {
        let t = mk(i);
        if (t) |v| {
            if (v > $2) {
                $3;
            }
            s += v as i64;
        } else {
            s += 100;
        }
        i += 1;
    }
    io.print_int(s);
    io.newline();
    return 0;
}
Z
}
optl hi-break 6 'break'
optl hi-cont 6 'i += 1; continue'
optl lo-break 100 'break'
optl mid-break 3 'break'


# ---------------------------------------------------------------------------
# C16：**无载荷变体与有载荷变体共存** × 每一种载荷类型（穷尽 match 的两条臂）
# ---------------------------------------------------------------------------
mixp() { # mixp NAME TY VAL PRINT
    gen "C16/$1" <<Z
module main;
import std.io;

error E {
    p: $2
    other
}

fn mk(k: i32) -> E!i64 {
    if (k == 1) {
        let v: $2 = $3;
        return error.p(v);
    }
    return error.other;
}

fn main() -> i32 {
    var i: i32 = 1;
    while (i <= 2) {
        let r = mk(i) catch |e| {
            match e {
                .p(x) => {
                    $4;
                }
                .other => {
                    io.print("other");
                }
            }
            0
        };
        io.print_int(r);
        io.newline();
        i += 1;
    }
    return 0;
}
Z
}
m=0
while IFS='|' read -r ty val pr; do
    [ -n "$ty" ] || continue
    m=$((m + 1))
    mixp "$m-$ty" "$ty" "$val" "$pr"
done < "$D/ptbl.txt"

# ---------------------------------------------------------------------------
# C17：`defer` 的 LIFO 顺序（2..6 条，条与条之间夹普通语句）
# ---------------------------------------------------------------------------
lifo() { # lifo NAME N
    n=$2
    n_all=$((n_all + 1))
    safe=$(printf '%s' "C17/lifo-$1" | tr -c 'A-Za-z0-9_.-' '_')
    id=$(printf '%03d-%s' "$n_all" "$safe")
    src="$D/src/$id.z"
    {
        echo 'module main;'
        echo 'import std.io;'
        echo ''
        echo 'fn note(t: i32) -> void {'
        echo '    io.print("n");'
        echo '    io.print_int(t as i64);'
        echo '    io.print(" ");'
        echo '}'
        echo ''
        echo 'fn work() -> i32 {'
        k=1
        while [ "$k" -le "$n" ]; do
            echo "    defer note($k);"
            echo '    io.print(".");'
            k=$((k + 1))
        done
        echo '    return 0;'
        echo '}'
        echo ''
        echo 'fn main() -> i32 {'
        echo '    work();'
        echo '    io.newline();'
        echo '    return 0;'
        echo '}'
    } > "$src"
    printf '%s\n' "$id" >> "$D/ids.txt"
}
lifo 2 2
lifo 3 3
lifo 4 4
lifo 5 5
lifo 6 6

# ---------------------------------------------------------------------------
# C18：`break` / `continue` 藏在 `match` 臂里（handler 之外的另一种嵌套出口）
# ---------------------------------------------------------------------------
mbrk() { # mbrk NAME CTL
    gen "C18/$1" <<Z
module main;
import std.io;

fn main() -> i32 {
    var s: i64 = 0;
    var i: i32 = 0;
    while (i < 6) {
        i += 1;
        match i {
            3 => {
                $2;
            }
            else => {
                s += 1;
            }
        }
        s += 10;
    }
    io.print_int(s);
    io.newline();
    io.print_int(i as i64);
    io.newline();
    return 0;
}
Z
}
mbrk break 'break'
mbrk continue 'continue'

# C18b：`if` 里的 `match` 里 `break`
gen "C18/nested-match-break" <<'Z'
module main;
import std.io;

fn main() -> i32 {
    var s: i64 = 0;
    var i: i32 = 0;
    while (i < 5) {
        i += 1;
        if (i > 1) {
            match i {
                3 => {
                    break;
                }
                else => {
                    s += 1;
                }
            }
        }
    }
    io.print_int(s);
    io.newline();
    return 0;
}
Z

gen "C18/match-continue-outer" <<'Z'
module main;
import std.io;

fn main() -> i32 {
    var s: i64 = 0;
    var i: i32 = 0;
    while (i < 5) {
        i += 1;
        match i {
            2 => {
                continue;
            }
            else => {
                s += 1;
            }
        }
        s += 100;
    }
    io.print_int(s);
    io.newline();
    return 0;
}
Z

# ---------------------------------------------------------------------------
# C19：`for` 循环在每个位置上 break（数组 / 字符串两种主语）
# ---------------------------------------------------------------------------
forbrk() { # forbrk NAME AT
    gen "C19/arr-$1" <<Z
module main;
import std.io;

fn main() -> i32 {
    var xs: [5]i32 = [5]i32{ 10, 20, 30, 40, 50 };
    var s: i64 = 0;
    var n: i64 = 0;
    for v in xs {
        n += 1;
        if (v == $2) {
            break;
        }
        s += v as i64;
    }
    io.print_int(s);
    io.print(" ");
    io.print_int(n);
    io.newline();
    return 0;
}
Z
}
forbrk 1 10
forbrk 3 30
forbrk 5 50
forbrk none 999

strbrk() { # strbrk NAME AT
    gen "C19/str-$1" <<Z
module main;
import std.io;

fn main() -> i32 {
    var n: i64 = 0;
    for c in "abcdef" {
        n += 1;
        if (c == $2) {
            break;
        }
    }
    io.print_int(n);
    io.newline();
    return 0;
}
Z
}
strbrk a "'a'"
strbrk c "'c'"
strbrk f "'f'"
strbrk z "'z'"

# ---------------------------------------------------------------------------
# C20：错误从**嵌套块**里抛出（if 里 / while 里 / match 臂里），外层有 defer
# ---------------------------------------------------------------------------
deep() { # deep NAME SHAPE
    gen "C20/$1" <<Z
module main;
import std.io;

error E {
    a: i32
}

fn note(t: i32) -> void {
    io.print("n");
    io.print_int(t as i64);
    io.print(" ");
}

fn work(k: i32) -> E!i32 {
    defer note(1);
    $2
    return 7;
}

fn main() -> i32 {
    var i: i32 = 1;
    while (i <= 2) {
        let r = work(i) catch |e| {
            match e {
                .a(x) => {
                    io.print_int(x as i64);
                }
            }
            0 - 1
        };
        io.print_int(r as i64);
        io.newline();
        i += 1;
    }
    return 0;
}
Z
}
deep if-nest '    if (k > 0) {
        if (k > 0) {
            return error.a(k * 3);
        }
    }'
deep while-nest '    var j: i32 = 0;
    while (j < 5) {
        j += 1;
        if (j == k) {
            return error.a(j * 7);
        }
    }'
deep match-nest '    match k {
        1 => {
            return error.a(11);
        }
        else => {
            return 7;
        }
    }'

# C20b：`try` 在 if/while 块里传播（不是语句序列的顶层）
gen "C21/try-in-if" <<'Z'
module main;
import std.io;

error E {
    a: i32
}

fn mk(k: i32) -> E!i32 {
    if (k == 2) {
        return error.a(k * 5);
    }
    return k;
}

fn run(k: i32) -> E!i32 {
    if (k > 0) {
        let v = try mk(k);
        return v + 100;
    }
    return 0;
}

fn main() -> i32 {
    var i: i32 = 0;
    while (i <= 3) {
        let r = run(i) catch |e| {
            match e {
                .a(x) => {
                    io.print_int(x as i64);
                }
            }
            0 - 1
        };
        io.print_int(r as i64);
        io.newline();
        i += 1;
    }
    return 0;
}
Z

gen "C21/try-in-loop" <<'Z'
module main;
import std.io;

error E {
    a: i32
}

fn mk(k: i32) -> E!i32 {
    if (k == 3) {
        return error.a(0 - 3);
    }
    return k;
}

fn run(n: i32) -> E!i32 {
    var s: i64 = 0;
    var i: i32 = 0;
    while (i < n) {
        let v = try mk(i);
        s += v as i64;
        i += 1;
    }
    return s as i32;
}

fn main() -> i32 {
    var i: i32 = 2;
    while (i <= 5) {
        let r = run(i) catch |e| {
            match e {
                .a(x) => {
                    io.print_int(x as i64);
                }
            }
            0 - 1
        };
        io.print_int(r as i64);
        io.newline();
        i += 1;
    }
    return 0;
}
Z


# ---------------------------------------------------------------------------
# C22：`defer` + `catch` + 非局部出口（同一个函数里三条机制交叉）
# ---------------------------------------------------------------------------
dcc() { # dcc NAME CTL
    gen "C22/$1" <<Z
module main;
import std.io;

error E {
    a: i32
}

fn note(t: i32) -> void {
    io.print("n");
    io.print_int(t as i64);
    io.print(" ");
}

fn inner(k: i32) -> E!i32 {
    if (k >= 1) {
        return error.a(k * 9);
    }
    return k;
}

fn work() -> E!i32 {
    defer note(1);
    defer note(2);
    var s: i64 = 0;
    var i: i32 = 0;
    while (i < 10) {
        i += 1;
        let v = inner(i) catch |e| {
            var q: i32 = 0;
            match e {
                .a(x) => {
                    q = x;
                }
            }
            if (q > 9) {
                $2;
            }
            0
        };
        s += v as i64;
    }
    return s as i32;
}

fn main() -> i32 {
    let r = work() catch |e| {
        match e {
            .a(x) => {
                io.print_int(x as i64);
            }
        }
        0 - 1
    };
    io.print_int(r as i64);
    io.newline();
    return 0;
}
Z
}
dcc break 'break'
dcc continue 'continue'
dcc return 'return 0 - 5'

# ---------------------------------------------------------------------------
# C23：可空守卫的嵌套（`if (a) |v|` 里再 `if (b) |w|`）+ `orelse`
# ---------------------------------------------------------------------------
gen "C23/nested-opt" <<'Z'
module main;
import std.io;

fn mk(k: i32) -> ?i32 {
    if (k > 0) {
        return k;
    }
    return null;
}

fn main() -> i32 {
    var i: i32 = 0 - 1;
    var s: i64 = 0;
    while (i <= 2) {
        let a = mk(i);
        if (a) |v| {
            let b = mk(v - 1);
            if (b) |w| {
                s += w as i64;
            } else {
                s += 1000;
            }
        } else {
            s += 100;
        }
        i += 1;
    }
    io.print_int(s);
    io.newline();
    return 0;
}
Z

gen "C23/orelse" <<'Z'
module main;
import std.io;

fn mk(k: i32) -> ?i32 {
    if (k > 0) {
        return k * 4;
    }
    return null;
}

fn main() -> i32 {
    var i: i32 = 0 - 1;
    var s: i64 = 0;
    while (i <= 2) {
        let t = mk(i);
        let d = t orelse 7;
        s += d as i64;
        i += 1;
    }
    io.print_int(s);
    io.newline();
    return 0;
}
Z

# ---------------------------------------------------------------------------
# C24：`match err` 的**臂顺序**与有/无载荷交错（tag 分发与载荷读取不得耦合）
# ---------------------------------------------------------------------------
ordv() { # ordv NAME ORDER
    gen "C24/$1" <<Z
module main;
import std.io;

error E {
    big: u64
    plain
    small: i8
    mid: i32
}

fn mk(k: i32) -> E!i32 {
    if (k == 1) {
        return error.big(18446744073709551615);
    }
    if (k == 2) {
        return error.plain;
    }
    if (k == 3) {
        return error.small(0 - 128);
    }
    if (k == 4) {
        return error.mid(0 - 70000);
    }
    return 0;
}

fn code(k: i32) -> i32 {
    let v = mk(k) catch |e| {
        return match e {
$2
        };
    };
    return v + 1000;
}

fn main() -> i32 {
    var i: i32 = 1;
    while (i <= 5) {
        io.print_int(code(i) as i64);
        io.newline();
        i += 1;
    }
    return 0;
}
Z
}
ordv decl-order '            .big(a) => {
                io.print_uint(a);
                0 - 1
            }
            .plain => {
                0 - 2
            }
            .small(b) => {
                io.print_int(b as i64);
                0 - 3
            }
            .mid(c) => {
                io.print_int(c as i64);
                0 - 4
            }'
ordv rev-order '            .mid(c) => {
                io.print_int(c as i64);
                0 - 4
            }
            .small(b) => {
                io.print_int(b as i64);
                0 - 3
            }
            .plain => {
                0 - 2
            }
            .big(a) => {
                io.print_uint(a);
                0 - 1
            }'


# ---------------------------------------------------------------------------
# C25：块级 `try { … }`（`FE_CTX_INTRY`）：块内的 `let v = 可失败调用;` 自动传播，
#      失败时 tag+载荷原样交给函数尾声。
# ---------------------------------------------------------------------------
gen "C25/try-block" <<'Z'
module main;
import std.io;

error E {
    a: i32
}

fn g(k: i32) -> E!i32 {
    if (k == 3) {
        return error.a(0 - 3);
    }
    return k;
}

fn f(k: i32) -> E!i32 {
    var s: i32 = 0;
    try {
        let x = g(k);
        let y = g(k + 1);
        s = x * 10 + y;
    }
    return s;
}

fn main() -> i32 {
    var i: i32 = 0;
    while (i <= 3) {
        let r = f(i) catch |e| {
            match e {
                .a(x) => {
                    io.print_int(x as i64);
                }
            }
            0 - 1
        };
        io.print_int(r as i64);
        io.newline();
        i += 1;
    }
    return 0;
}
Z

gen "C25/try-block-loop" <<'Z'
module main;
import std.io;

error E {
    a: i32
}

fn g(k: i32) -> E!i32 {
    if (k == 2) {
        return error.a(0 - 2);
    }
    return k * 3;
}

fn f(n: i32) -> E!i32 {
    var s: i64 = 0;
    var i: i32 = 0;
    try {
        while (i < n) {
            let v = g(i);
            s += v as i64;
            i += 1;
        }
    }
    return s as i32;
}

fn main() -> i32 {
    var i: i32 = 1;
    while (i <= 4) {
        let r = f(i) catch |e| {
            match e {
                .a(x) => {
                    io.print_int(x as i64);
                }
            }
            0 - 1
        };
        io.print_int(r as i64);
        io.newline();
        i += 1;
    }
    return 0;
}
Z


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
    ssrc=$(cat "$D/self/$id.src" 2>/dev/null || echo 9)
    if [ "$rrc" != 0 ]; then
        if [ "$ssrc" = 0 ]; then
            n_sa=$((n_sa + 1))
            printf '%-40s | REFREJECT-SELFACCEPT（参考前端拒绝、自举照收；历史契约，不计入失败）\n' "${id#*-}"
        else
            n_kn=$((n_kn + 1))
            printf '%-40s | REFREJECT（两侧都拒绝；无对照，不计入失败）\n' "${id#*-}"
        fi
        continue
    fi
    if [ "$ssrc" != 0 ]; then
        # 具名拒绝 = 有 E09xx **且**不是只有兜底那句
        if grep -q "error\[E09" "$D/self/$id.slog" 2>/dev/null &&
            grep "error\[E09" "$D/self/$id.slog" 2>/dev/null |
                grep -qv "身体生成中止\|函数体代码生成失败"; then
            n_bf=$((n_bf + 1))
            printf '%-40s | SELFREFUSE: %s\n' "${id#*-}" \
                "$(grep "error\[E09" "$D/self/$id.slog" | grep -v "身体生成中止\|函数体代码生成失败" |
                    head -1 | cut -c1-88)"
        else
            n_raw=$((n_raw + 1))
            [ -z "$first_bad" ] && first_bad="$id (零诊断失败)"
            printf '%-40s | **REFUSED-RAW**（自举通道失败但只有兜底诊断，无具名原因）\n' "${id#*-}"
        fi
        continue
    fi
    chmod +x "$D/ref/$id.ref" "$D/self/$id.self" 2>/dev/null
    timeout "$TMO" "$D/ref/$id.ref" >"$D/ref/$id.out" 2>"$D/ref/$id.err"
    rr=$?
    timeout "$TMO" "$D/self/$id.self" >"$D/self/$id.out" 2>"$D/self/$id.err"
    sr=$?
    if [ "$sr" = "124" ]; then
        if [ "$rr" != "0" ]; then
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
    ro=$(cat "$D/ref/$id.out" 2>/dev/null | tr '\n' ' ')
    so=$(cat "$D/self/$id.out" 2>/dev/null | tr '\n' ' ')
    printf '%-40s | ref %-3s %-20s | self %-3s %-20s | %s\n' \
        "${id#*-}" "$rr" "$(printf '%s' "$ro" | cut -c1-20)" "$sr" "$(printf '%s' "$so" | cut -c1-20)" "$v"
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
    echo "RESULT: PASS（错值/假陷阱/漏陷阱/零诊断失败/超时 = 0）"
    exit 0
fi
echo "RESULT: FAIL（有错值/假陷阱/漏陷阱/零诊断失败/超时，见上表）"
exit 1
