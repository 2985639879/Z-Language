#!/bin/bash
# ccself_gaps.sh — 把 `z build --cc=self`（Z 写的后端 / 自举路径）在正向语料上
# **失败的用例按原因分桶**，并按影响面排好序打印出来。
#
# 用法：
#   bash tools/ccself_gaps.sh               # 构造支持表 + 分桶表 + 逐例原因 + 摘要
#   bash tools/ccself_gaps.sh --quiet       # 只打印分桶表 + 摘要（可被门禁/脚本解析）
#   bash tools/ccself_gaps.sh --no-probe    # 跳过探针测量（只按后端诊断文本分桶）
#   Z_SELF_BACKEND=/path/to/zself bash tools/ccself_gaps.sh
#
# 环境变量：Z（z 可执行文件）、Z_SELF_BACKEND、CASE_TIMEOUT（单例秒数，默认 30）。
# 退出码：0 = 分类完成（**用例失败是数据，不是工具的错误**）；
#         2 = 工具链/自举后端缺失或参数错误（不会打印任何假结果）；
#         1 = 工具自身的账目不自洽（用例没被完整归类，属于工具 bug，不是后端问题）。
#
# === 为什么要这个工具 =====================================================
# `tests/selfhost/ccself_floor.txt` + `tools/ccself_report.sh` 只回答"**几个**用例能编 /
# 行为与参考实现一致"（写这个工具时是 compiles 5/53、identical 4/53 —— 那是快照，现状一律
# 用 `bash tools/ccself_report.sh --quiet` 现测，别抄这里的数字）。它们不回答"剩下的**为什么**
# 编不了"，于是每次推进都要人工读错误、猜影响面，也就无法诚实地说"做掉这个特性可以
# 解锁 N 个用例"。本工具把失败用例自动、可复现地归类，并给出每个桶的用例数。
#
# === 现实：后端现在几乎不区分失败原因 =====================================
# 先跑一遍语料收集**实际**诊断（这是分桶的出发点，不是猜的；数字取自 compiles 5/53 那一刻）：
#   * 当时的 48 个失败里，**只有 18 个**带具体诊断 —— 全是 import 相关：
#       selfexpr: error[E0901]: `import std.<mod>` — only `import std.io;` is mapped …
#       selfexpr: error[E0901]: too many `import` declarations (FE_MAX_IMPORTS)
#   * 其余 30 个只有一句通用拒绝：`calc: bad expression`
#     （selfhost/calc.z:110 是**唯一**发射点，前端/后端子集不匹配时不带任何细节）。
# 所以纯按诊断文本分桶只会得到「18 个 import + 30 个 other:bad-expression」
# （`--no-probe` 就是这个退化视图，可以自己跑一遍看清"只有诊断文本"有多无用），
# 对排优先级毫无用处。因此本工具分**两层**：
#
#   第一层（权威，后端自己说的）：诊断文本 → `import-std-other` / `import-limit` /
#     `import-malformed` / `import-too-large` / `other:<消息前三个词>`。
#   第二层（对通用拒绝做归因，需证据）：把每个"受阻构造"写成**一个最小探针程序**
#     （只用到那一种构造），**现场**量它现在被后端接受还是拒绝；再从用例源码里找
#     该构造**第一次出现的位置**，取其中最早的那个作为桶。
#     关键点：桶只在"探针此刻确实被拒绝"时才成立 —— 谁把该特性做进后端，探针就会
#     翻成 accepted，一批用例自动换桶、从表里消失。分类表因此**自更新**，不会过期撒谎。
#     构造不存在（探针 accepted）或用例里找不到任何受阻构造 → 落到 `other:<前三个词>`。
#
# 归因的诚实边界（读表时请记住）：
#   * 一个用例常常**同时**踩多个坑（例如 dyn_dispatch 同时用到 interface/impl、方法、
#     defer、f64）；本工具只报"按源码顺序最早出现的那个受阻构造"，即最内层/最先撞墙
#     的那个。--quiet 之外的输出会额外打印 N 个"受阻构造 ≥2"的用例数量，提醒"排掉这个
#     桶不代表该用例就能过"。
#   * 桶是**带证据的假设**，不是判决。它不参与任何 pass/fail 门禁（见文末"关于门禁"）。
#
# === 桶的含义 =============================================================
#   import-std-other   后端只映射了 `import std.io;`（builtin io shim）。用例 import 了
#                      别的 std 模块（std.text / std.crypto / std.sync / std.mem / std.sort /
#                      std.collections / std.core / std.obs_rt …）。括号里记的是模块名。
#                      注意：这一桶的"解锁"要靠**逐个模块**的 shim/合并，不是一条特性。
#   import-limit        import 条数超过 FE_MAX_IMPORTS（只有一个用例，stdlib_api）。
#   comptime            `comptime {}` 块/表达式（含 @typeInfo 一族反射）。
#   generics            `fn f<T>` / `struct S<T>` / `enum E<T>` 等泛型声明或实例化。
#   dyn-interface       `interface` / `impl T for U` / `dyn T` 动态分发。
#   error-infer-set     推断错误集 `-> !T`（具名错误集 `E!T` 目前是**支持**的）。
#   error-payload       带载荷的错误集 `error E { bad: i32 }`（当前探针显示已支持）。
#   method-self         结构体方法 `fn m(self: &S)` / `self: &mut S`。
#   fn-pointer          函数指针类型 `fn(i32) -> i32`（形参/返回值/let 绑定）。
#   try-block           `try { ... }` 块（区别于 `try f();` 前缀 try）。
#   defer               `defer <stmt>`。
#   mut-ref-param       `&mut T` 形参 + 解引用写。
#   pointer-arith-write `*(p + 0) = v` / `*mut [N]T` 聚合指针写（`#![unsafe]` 家族）。
#   pointer-write       其它 `*mut T` 用法（裸指针一般形状）。
#   float               `f32`/`f64`（含错误载荷里的浮点槽）。
#   char-literal        字符字面量 `'Z'`。
#   optional            `?T` / `if (x) |v|` / `orelse`。
#   void-fn             `-> void` 的**普通**函数（`fn main() -> !void` 是接受的）。
#   str-return          返回 `str` / `[]u8` 的函数。
#   match-value         `match` 作**值**（`return match x { … };` / `let v = match …`）。
#   block-tail-expr     块尾表达式（`if (c) { 1 } else { 0 }`、块内裸 `code` 等）。
#   shared-class        `shared class`。
#   concurrency         `spawn` / `scope {}` / channel。
#   bitops              `<<` / `>>` / `~`（按位运算）。
#   wide-literal        超过 2^53 的整数字面量（64 位算术前沿）。
#   str-index-shortcircuit  `and`/`or` 短路链里对 `str`/切片的下标访问。
#   io-print-float      `io.print_float` / `io.flush`（io shim 未映射的成员）。
#   other:<三个词>      以上都不成立时，直接拿后端首条诊断的前三个词拼成的桶名。
#
# === 怎么重跑 / 怎么读 =====================================================
#   bash tools/ccself_gaps.sh --quiet            # 只要一行结论 + 桶表
#   bash tools/ccself_gaps.sh | less             # 看"构造支持表"（哪些构造现在是红的）
#   Z_SELF_BACKEND=$PWD/zig-out/bin/zself bash tools/ccself_gaps.sh
#   # 后端要从本树现场构建（别用 zig-out 里的旧二进制，否则数字偏低）：
#   z build selfhost/calc.z -o zig-out/bin/zself
# 测量前提：同一个时刻跑 `tools/ccself_report.sh --quiet`，两个工具的 compiles 必须一致
# （本工具只算 compiles —— identical 需要跑二进制比对，那是 ccself_report 的职责）。
#
# === 关于门禁 =============================================================
# 本工具**不**被任何门禁调用，也不该被调用：分桶是"诊断"，不是 pass/fail。后端每落一个
# 特性，用例会从某个桶搬到另一个桶，用例数会抖动；把它钉成下限只会逼着人们去改桶名。
# 真正的下限门禁仍然是 tests/selfhost/run.sh 第 42 块读的 ccself_floor.txt（compiles /
# identical 两个数字）。本工具的产物是给人排优先级用的一句话：
#   ccself gaps: failing N/53, distinct buckets K, largest bucket <name> (<count>)
#
# 不在仓库里留任何产物：所有中间文件都在 mktemp 临时目录里，退出时删掉。
# ===
set -u

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd) || exit 2
cd "$ROOT" || exit 2

QUIET=0
DO_PROBE=1
for arg in "$@"; do
    case "$arg" in
        --quiet | -q)
            QUIET=1
            ;;
        --no-probe)
            DO_PROBE=0
            ;;
        -h | --help)
            awk 'NR > 1 { if ($0 ~ /^# ===/) exit; sub(/^# ?/, ""); print }' "$0"
            exit 0
            ;;
        *)
            printf 'ccself_gaps: unknown argument %s (only --quiet / --no-probe are accepted)\n' "$arg" >&2
            exit 2
            ;;
    esac
done

# --- 工具链（与 tools/ccself_report.sh 完全一致的查找顺序） ------------------
Z=${Z:-"$ROOT/zig-out/bin/z"}
if [ ! -x "$Z" ]; then
    Z="$ROOT/z"
fi
if [ ! -x "$Z" ]; then
    echo "ccself_gaps: no usable z CLI (looked at \$Z, zig-out/bin/z, ./z)" >&2
    exit 2
fi

if [ -n "${Z_SELF_BACKEND:-}" ]; then
    BACKEND=$Z_SELF_BACKEND
elif [ -x "$ROOT/zig-out/bin/zself" ]; then
    BACKEND="$ROOT/zig-out/bin/zself"
else
    BACKEND=""
fi
if [ -z "$BACKEND" ] || [ ! -x "$BACKEND" ]; then
    cat >&2 <<EOF
ccself_gaps: bootstrap missing — no self-hosted backend (\`--cc=self\` backend) found.
  looked for: \$Z_SELF_BACKEND${Z_SELF_BACKEND:+ = $Z_SELF_BACKEND}
              $ROOT/zig-out/bin/zself
  build it once with: z build selfhost/calc.z -o zig-out/bin/zself
  (nothing classified: printing an empty table here would be a lie, so this exits 2 instead)
EOF
    exit 2
fi
export Z_SELF_BACKEND=$BACKEND

STALE=""
if [ -n "$(find "$ROOT/selfhost/calc.z" "$ROOT/std/selfexpr.z" -newer "$BACKEND" 2>/dev/null | head -1)" ]; then
    STALE="$BACKEND is older than selfhost/calc.z or std/selfexpr.z"
    {
        echo "ccself_gaps: WARNING: $STALE"
        echo "  the buckets below describe that stale binary; rebuild it with:"
        echo "    z build selfhost/calc.z -o zig-out/bin/zself"
    } >&2
fi

# --- 临时目录（唯一写入点；退出即删） -------------------------------------
TMP=$(mktemp -d "${TMPDIR:-/tmp}/z-ccself-gaps.XXXXXX") || exit 2
trap 'chmod -R u+w "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT HUP INT TERM
mkdir -p "$TMP/probe" "$TMP/res" "$TMP/case" "$TMP/stripped"

CASE_TIMEOUT=${CASE_TIMEOUT:-30}
TO=()
if command -v timeout >/dev/null 2>&1; then
    TO=(timeout "$CASE_TIMEOUT")
fi

STARTED=$(date -Iseconds)

# =========================================================================
# 第一层：诊断文本 → 桶（后端自己说的话，权威）
# 第二层：通用拒绝 → 构造探针 + 源码位置（见文末 ladder）
# =========================================================================

# 每个受阻构造的最小探针程序。要求：只用到那**一种**构造，且是参考实现认可的合法 Z
# （脚本会先用 `z check` 验证；不合法就记 invalid-probe 并**不**参与归因，宁缺勿假）。
probe_src() {
    case "$1" in
        comptime)
            cat <<'ZEOF'
const N: i32 = comptime {
    1 + 2
};

fn main() -> i32 {
    return N;
}
ZEOF
            ;;
        generics)
            cat <<'ZEOF'
fn id<T>(x: T) -> T {
    return x;
}

fn main() -> i32 {
    return id(7);
}
ZEOF
            ;;
        dyn-interface)
            cat <<'ZEOF'
interface Shape {
    fn area(self: &Self) -> i32;
}

struct P {
    w: i32
}

impl Shape for P {
    fn area(self: &P) -> i32 {
        return self.w;
    }
}

fn main() -> i32 {
    let p = P { w: 3 };
    return p.area();
}
ZEOF
            ;;
        error-infer-set)
            cat <<'ZEOF'
fn f(ok: bool) -> !i32 {
    if (ok) {
        return 1;
    }
    return error.oops;
}

fn main() -> i32 {
    let v = f(true) catch |e| {
        return 9;
    };
    return v;
}
ZEOF
            ;;
        error-payload)
            cat <<'ZEOF'
error Bad {
    oops: i32
}

fn f() -> Bad!i32 {
    return error.oops(5);
}

fn main() -> i32 {
    let v = f() catch |e| {
        match e {
            .oops(x) => {
                return x;
            }
        }
    };
    return v;
}
ZEOF
            ;;
        method-self)
            cat <<'ZEOF'
struct C {
    v: i32

    fn get(self: &C) -> i32 {
        return self.v;
    }
}

fn main() -> i32 {
    let c = C { v: 4 };
    return c.get();
}
ZEOF
            ;;
        fn-pointer)
            cat <<'ZEOF'
fn dbl(x: i32) -> i32 {
    return x * 2;
}

fn main() -> i32 {
    let f: fn(i32) -> i32 = dbl;
    return f(3);
}
ZEOF
            ;;
        try-block)
            cat <<'ZEOF'
fn safe(a: i32) -> !i32 {
    if (a == 0) {
        return error.bad;
    }
    return a;
}

fn report(a: i32) -> !void {
    try {
        let x = safe(a);
        let y = x + 1;
    }
}

fn main() -> i32 {
    return 1;
}
ZEOF
            ;;
        defer)
            cat <<'ZEOF'
fn say(x: i32) -> i32 {
    return x;
}

fn main() -> i32 {
    defer say(1);
    return 3;
}
ZEOF
            ;;
        mut-ref-param)
            cat <<'ZEOF'
fn bump(p: &mut i32) -> void {
    *p = *p + 1;
    return;
}

fn main() -> i32 {
    var v = 1;
    bump(&mut v);
    return v;
}
ZEOF
            ;;
        pointer-arith-write)
            cat <<'ZEOF'
#![unsafe]
struct Pair {
    x: i32
    y: i32
}

fn fill(p: *mut [2]u8) -> void {
    (*p)[0] = 7;
    return;
}

fn main() -> i32 {
    var a = [2]u8{ 0, 0 };
    let q = (&mut a[0]) as *mut [2]u8;
    fill(q);
    return 1;
}
ZEOF
            ;;
        pointer-write)
            cat <<'ZEOF'
#![unsafe]
fn fill(p: *mut u8) -> i32 {
    *(p + 0) = 9;
    return 1;
}

fn main() -> i32 {
    var buf = [4]u8{ 1, 2, 3, 4 };
    let q = (&mut buf[0]) as *mut u8;
    return fill(q);
}
ZEOF
            ;;
        float)
            cat <<'ZEOF'
fn main() -> i32 {
    let x: f64 = 1.5;
    let y = x * 2.0;
    return 0;
}
ZEOF
            ;;
        char-literal)
            cat <<'ZEOF'
fn main() -> i32 {
    let c = 'Z';
    if (c == 'Z') {
        return 1;
    }
    return 0;
}
ZEOF
            ;;
        optional)
            cat <<'ZEOF'
fn main() -> i32 {
    let x: ?i32 = null;
    if (x) |v| {
        return v;
    }
    return 0;
}
ZEOF
            ;;
        void-fn)
            cat <<'ZEOF'
fn hello() -> void {
    return;
}

fn main() -> i32 {
    hello();
    return 1;
}
ZEOF
            ;;
        str-return)
            cat <<'ZEOF'
fn nm() -> str {
    return "ab";
}

fn main() -> i32 {
    let s = nm();
    return 1;
}
ZEOF
            ;;
        match-value)
            cat <<'ZEOF'
fn main() -> i32 {
    let n = 0;
    return match n {
        0 => {
            return 5;
        }
        else => {
            return 6;
        }
    };
}
ZEOF
            ;;
        block-tail-expr)
            cat <<'ZEOF'
fn sign(x: i32) -> i32 {
    if (x > 0) {
        1
    } else {
        0
    }
}

fn main() -> i32 {
    return sign(3);
}
ZEOF
            ;;
        shared-class)
            cat <<'ZEOF'
shared class C {
    value: i64
}

fn main() -> i32 {
    var c = C { value: 7 };
    return 1;
}
ZEOF
            ;;
        concurrency)
            cat <<'ZEOF'
fn work(v: i32) -> i32 {
    return v;
}

fn main() -> i32 {
    scope {
        spawn work(3);
    }
    return 1;
}
ZEOF
            ;;
        bitops)
            cat <<'ZEOF'
fn main() -> i32 {
    let a: i32 = 17;
    let b = a << 2;
    let c = ~a;
    return b + c;
}
ZEOF
            ;;
        wide-literal)
            cat <<'ZEOF'
fn main() -> i32 {
    let big: i64 = 9007199254740993;
    let x = big + 7;
    return 1;
}
ZEOF
            ;;
        str-index-shortcircuit)
            cat <<'ZEOF'
fn main() -> i32 {
    let a = "abcd";
    if (@len(a) > 3 and a[4] == 44) {
        return 1;
    }
    return 0;
}
ZEOF
            ;;
        io-print-float)
            cat <<'ZEOF'
module main;

import std.io;

fn main() -> i32 {
    io.print_float(1.5);
    return 1;
}
ZEOF
            ;;
        *)
            return 1
            ;;
    esac
}

# ladder：`构造id|探针id|源码识别正则`（正则作用在**去过行注释**的源码上，行号保持不变；
# 同一行命中多个构造时按本表顺序取前者）。顺序 = 表内顺序，被"源文件里首次出现的行号"
# 压过：归因规则是"源码顺序上最早的受阻构造"，本表顺序只用来打破同行并列。
LADDER_TABLE() {
    cat <<'ZEOF'
comptime|comptime|\bcomptime\b
generics|generics|\b(fn|struct|enum|interface|shared class) +[A-Za-z_][A-Za-z0-9_]* *<|[A-Z][A-Za-z0-9_]* *< *[A-Za-z\[]
dyn-interface|dyn-interface|^ *(interface|impl) |\bdyn +[A-Z]
error-infer-set|error-infer-set|-> *! *[^v]
method-self|method-self|\bfn +[A-Za-z_][A-Za-z0-9_]* *\( *self:
error-payload|error-payload|\berror +[A-Z][A-Za-z0-9_]* *\{[^}]*:|return +error\.[a-z_]+ *\(
fn-pointer|fn-pointer|-> *fn *\(|: *fn *\(
try-block|try-block|\btry *\{
defer|defer|\bdefer +
mut-ref-param|mut-ref-param|: *&mut +
pointer-arith-write|pointer-arith-write|\*\([a-z_]+ *\+|\*mut +\[
pointer-write|pointer-write|\*mut +|\* *\( *[a-z_]+ *[+)]
float|float|\b(f32|f64)\b
char-literal|char-literal|'[^']'
optional|optional|\?[A-Za-z]|\borelse\b|if *\([a-z_][A-Za-z0-9_]*\) *\|
void-fn|void-fn|-> *void
str-return|str-return|-> *str\b|-> *\[\]u8
match-value|match-value|\breturn +match\b|= *match\b
shared-class|shared-class|\bshared +class\b
concurrency|concurrency|\bspawn +|\bscope *\{|channel
bitops|bitops|<<|>>|~[A-Za-z(]
wide-literal|wide-literal|[0-9]{16,}
str-index-shortcircuit|str-index-shortcircuit|\b(and|or) +[a-z_][A-Za-z0-9_]*\[
io-print-float|io-print-float|\bprint_float\b|\bflush\(
ZEOF
}

PROBE_IDS=()
while IFS='|' read -r _id _probe _pat; do
    [ -n "${_id:-}" ] || continue
    PROBE_IDS+=("$_probe")
done < <(LADDER_TABLE)

# --- 探针测量：accepted / refused / invalid-probe --------------------------
: >"$TMP/probe_status.txt"
if [ "$DO_PROBE" -eq 0 ]; then
    for pid in "${PROBE_IDS[@]}"; do
        printf '%s unprobed\n' "$pid" >>"$TMP/probe_status.txt"
    done
else
    for pid in "${PROBE_IDS[@]}"; do
        pf="$TMP/probe/$pid.z"
        probe_src "$pid" >"$pf" 2>/dev/null || {
            printf '%s invalid-probe\n' "$pid" >>"$TMP/probe_status.txt"
            continue
        }
        if ! "$Z" check "$pf" >"$TMP/probe/$pid.check" 2>&1; then
            st=invalid-probe
        elif "$Z" build --cc=self "$pf" -o "$TMP/probe/$pid.bin" >"$TMP/probe/$pid.build" 2>&1 &&
            [ -x "$TMP/probe/$pid.bin" ]; then
            st=accepted
        else
            st=refused
        fi
        printf '%s %s\n' "$pid" "$st" >>"$TMP/probe_status.txt"
    done
fi

# 探针结果只读一次（每个用例都要问 24 次，别每次都 fork 一个 awk）
PST_OK=0
declare -A PST=() 2>/dev/null && PST_OK=1
if [ "$PST_OK" -eq 1 ]; then
    while read -r _k _v; do
        [ -n "${_k:-}" ] || continue
        PST["$_k"]=$_v
    done <"$TMP/probe_status.txt"
fi
probe_status() { # $1 = probe id → accepted|refused|invalid-probe|unprobed|(missing)
    if [ "$PST_OK" -eq 1 ]; then
        printf '%s' "${PST[$1]:-missing}"
        return
    fi
    awk -v k="$1" '$1 == k { print $2; found = 1 } END { if (!found) print "missing" }' "$TMP/probe_status.txt"
}

# 去掉行注释（`//` 前面不是引号才当注释），行数不变 → 后续 grep -n 的行号就是原行号。
strip_comments() {
    sed -e 's:\(^\|[^":]\)//.*:\1:' "$1" 2>/dev/null
}

# 块尾表达式探针（逐行看：整行就是一个裸标识符/字面量/调用，且没有 `;`/`{`/`}`）。
# 用 awk 是因为"排除关键字开头"这种条件用一条 grep -E 表达不清楚。
tail_expr_line() { # $1 = stripped source → 首个块尾表达式行号（无则空）
    awk '
        /^[[:space:]]*(fn|pub|struct|enum|error|interface|impl|shared|module|import|const|let|var|return|if|else|while|for|match|defer|try|spawn|scope|unsafe|break|continue|#|\/\/)/ { next }
        /[;{}]/ { next }
        /^[[:space:]]+([A-Za-z_][A-Za-z0-9_.]*|[-]?[0-9]+|[A-Za-z_][A-Za-z0-9_.]*\(.*\))[[:space:]]*$/ { print NR; exit }
    ' "$1" 2>/dev/null
}

# 首个匹配行号（无匹配 → 空）
first_line_of() { # $1 = stripped source, $2 = ERE
    grep -nE -- "$2" "$1" 2>/dev/null | head -1 | cut -d: -f1
}

# --- 单例分类：$1 = 建日志 → stdout 打印 "<bucket>\t<module>" ---------------
classify() {
    local log=$1 src=$2 stripped
    local diag bucket module first
    # 有信息量的首条诊断（后端自己的话）
    diag=$(grep -m1 -E 'error\[|selfexpr:|calc:' "$log" 2>/dev/null | cut -c1-140)
    [ -n "$diag" ] || diag=$(grep -m1 -v '^[[:space:]]*$' "$log" 2>/dev/null | cut -c1-140)

    module=""
    # 第一层：诊断文本
    if printf '%s' "$diag" | grep -qE 'import std\.'; then
        module=$(printf '%s' "$diag" | grep -o '`import std\.[a-z_0-9.]*`' | head -1 | tr -d '`' | sed 's/^import //')
        printf 'import-std-other\t%s\n' "${module:-std.?}"
        return
    fi
    if printf '%s' "$diag" | grep -q 'too many `import`'; then
        printf 'import-limit\t\n'
        return
    fi
    if printf '%s' "$diag" | grep -q 'malformed `import`'; then
        printf 'import-malformed\t\n'
        return
    fi
    if printf '%s' "$diag" | grep -q 'merged source exceeds'; then
        printf 'import-too-large\t\n'
        return
    fi

    # 第二层：通用拒绝 → 受阻构造（探针此刻被拒绝）里，源码顺序最早的那个
    stripped="$TMP/stripped/$(basename "$src" .z).z"
    [ -e "$stripped" ] || strip_comments "$src" >"$stripped"
    bucket=""
    first=""
    local best_n="" best_id=""
    while IFS='|' read -r id pid pat; do
        [ -n "${id:-}" ] || continue
        [ "$(probe_status "$pid")" = refused ] || continue
        first=$(first_line_of "$stripped" "$pat")
        if [ -n "$first" ] && { [ -z "$best_n" ] || [ "$first" -lt "$best_n" ]; }; then
            best_n=$first
            best_id=$id
        fi
    done < <(LADDER_TABLE)
    # 块尾表达式单独处理（不是一条 grep 能表达的）
    if [ "$(probe_status block-tail-expr)" = refused ]; then
        first=$(tail_expr_line "$stripped")
        if [ -n "$first" ] && { [ -z "$best_n" ] || [ "$first" -lt "$best_n" ]; }; then
            best_n=$first
            best_id=block-tail-expr
        fi
    fi
    bucket=$best_id

    if [ -n "$bucket" ]; then
        printf '%s\t\n' "$bucket"
        return
    fi
    # 兜底：other:<消息前三个词>（把非字母数字压成空格再取词，保持可解析）
    local msg slug
    msg=$(printf '%s' "$diag" | sed -e 's/^[A-Za-z_.]*: *//' -e 's/[^A-Za-z0-9 ()]/ /g')
    slug=$(printf '%s' "$msg" |
        awk '{ n = NF; if (n > 3) n = 3; s = ""; for (i = 1; i <= n; i++) s = s (i > 1 ? "-" : "") $i; print s }')
    [ -n "$slug" ] || slug=no-diagnostic
    printf 'other:%s\t\n' "$slug"
}

# --- 跑语料 ---------------------------------------------------------------
TOTAL=0
NCOMP=0
for src in tests/cases/*.z; do
    [ -e "$src" ] || continue
    TOTAL=$((TOTAL + 1))
    name=$(basename "$src" .z)
    d="$TMP/case/$name"
    mkdir -p "$d"
    if "${TO[@]}" "$Z" build --cc=self "$src" -o "$d/bin" >"$d/build.log" 2>&1 && [ -x "$d/bin" ]; then
        NCOMP=$((NCOMP + 1))
        printf '%s\t%s\t%s\t%s\n' "$name" "" "" "compiled with --cc=self" >"$TMP/res/$name"
        continue
    fi
    strip_comments "$src" >"$TMP/stripped/$name.z"
    parsed=$(classify "$d/build.log" "$src")
    bucket=${parsed%%$'\t'*}
    module=${parsed#*$'\t'}
    # 逐例一行原因：首条有信息量的诊断
    diag=$(grep -m1 -E 'error\[|selfexpr:|calc:' "$d/build.log" 2>/dev/null | cut -c1-96)
    [ -n "$diag" ] || diag=$(grep -m1 -v '^[[:space:]]*$' "$d/build.log" 2>/dev/null | cut -c1-96)
    printf '%s\t%s\t%s\t%s\n' "$name" "$bucket" "$module" "${diag:-no output}" >"$TMP/res/$name"
done

# --- 汇总 ---------------------------------------------------------------
FAILED=$((TOTAL - NCOMP))
ALL="$TMP/all.tsv"
: >"$ALL"
for f in "$TMP"/res/*; do
    [ -e "$f" ] || continue
    cat "$f" >>"$ALL"
done
BUCKETS="$TMP/buckets.tsv"
LC_ALL=C sort -t$'\t' -k2,2 -k1,1 "$ALL" | awk -F'\t' '$2 != "" {
    c[$2]++
    if (!($2 in ex)) ex[$2] = $1
} END {
    for (b in c) printf "%d\t%s\t%s\n", c[b], b, ex[b]
}' | LC_ALL=C sort -t$'\t' -k1,1nr -k2,2 >"$BUCKETS"
K=$(wc -l <"$BUCKETS" | tr -d ' ')
SUM=$(awk -F'\t' '{ s += $1 } END { print s + 0 }' "$BUCKETS")

# 账目自洽：compiled + 每个用例恰好在**一个**桶里 = 总用例数
if [ $((NCOMP + SUM)) -ne "$TOTAL" ] || [ "$SUM" -ne "$FAILED" ]; then
    {
        echo "ccself_gaps: INTERNAL ERROR — accounting does not add up"
        echo "  total=$TOTAL compiled=$NCOMP failed=$FAILED classified=$SUM buckets=$K"
        echo "  a case was classified zero or twice; this is a bug in tools/ccself_gaps.sh"
    } >&2
    exit 1
fi

LARGEST=$(head -1 "$BUCKETS" | awk -F'\t' '{ printf "%s (%s)", $2, $1 }')

if [ "$QUIET" -eq 0 ]; then
    echo "# z: $Z"
    echo "# cc=self backend: $BACKEND"
    [ -n "$STALE" ] && echo "# backend STALE: $STALE — rebuild it (buckets below describe the stale binary)"
    echo "# cases: tests/cases/*.z ($TOTAL files)"
    echo "# commit: $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown), measured at $STARTED"
    echo "# layer 1 = the backend's own diagnostic text; layer 2 = 'this construct is refused right now'"
    echo "#            (one live minimal probe per construct) + where that construct first appears"
    echo "#            in the case source. A bucket only exists while its probe is refused."
    echo

    if [ "$DO_PROBE" -eq 1 ]; then
        echo "## construct support map (measured now, one minimal Z program per construct)"
        printf '%-24s | %-14s | %s\n' "construct" "probe / backend" "meaning if refused"
        printf -- '-------------------------+----------------+--------------------------\n'
        while IFS='|' read -r id pid _pat; do
            [ -n "${id:-}" ] || continue
            st=$(probe_status "$pid")
            case "$st" in
                accepted) note="supported (this bucket cannot fire)" ;;
                refused) note="backend rejects it -> bucket is live" ;;
                invalid-probe) note="probe is not valid Z (ignored, never faked)" ;;
                *) note="not measured (--no-probe)" ;;
            esac
            printf '%-24s | %-14s | %s\n' "$id" "$st" "$note"
        done < <(LADDER_TABLE)
        echo

        n_invalid=$(awk '$2 == "invalid-probe"' "$TMP/probe_status.txt" | wc -l | tr -d ' ')
        if [ "$n_invalid" -gt 0 ]; then
            echo "# WARNING: $n_invalid probe(s) are not valid Z — see the map above; those buckets are disabled"
        fi
    fi

    echo "## buckets (prioritised: case count desc, then name)"
    printf '%-26s | %-5s | %s\n' "bucket" "cases" "example case"
    printf -- '---------------------------+-------+-----------------------------\n'
    awk -F'\t' '{ printf "%-26s | %-5s | %s\n", $2, $1, $3 }' "$BUCKETS"
    echo

    # import 桶按模块细分（模块名才是那一桶的"解锁单位"）
    importmods=$(awk -F'\t' '$2 == "import-std-other" { print $3 }' "$ALL" | LC_ALL=C sort | uniq -c | sort -rn)
    if [ -n "$importmods" ]; then
        echo "## import-std-other by module (each module is its own unit of work)"
        printf '%s\n' "$importmods" | awk '{ n = $1; $1 = ""; sub(/^ /, ""); printf "  %3dx %s\n", n, $0 }'
        echo
    fi

    # 一个用例常常同时踩多个坑：数一数"受阻构造 ≥2"的用例（提示"排掉这个桶 ≠ 该用例能过"）
    : >"$TMP/hits.tsv"
    while IFS='|' read -r id pid pat; do
        [ -n "${id:-}" ] || continue
        [ "$(probe_status "$pid")" = refused ] || continue
        grep -lE -- "$pat" "$TMP/stripped"/*.z 2>/dev/null | sed 's:.*/::;s:\.z$::' |
            while read -r cn; do printf '%s\t%s\n' "$cn" "$id" >>"$TMP/hits.tsv"; done
    done < <(LADDER_TABLE)
    # 块尾表达式不是一条 grep，单独补进命中表
    if [ "$(probe_status block-tail-expr)" = refused ]; then
        for sf in "$TMP/stripped"/*.z; do
            [ -e "$sf" ] || continue
            [ -n "$(tail_expr_line "$sf")" ] || continue
            printf '%s\t%s\n' "$(basename "$sf" .z)" "block-tail-expr" >>"$TMP/hits.tsv"
        done
    fi
    multi=$(awk -F'\t' '{
        c[$1]++
        ids[$1] = ids[$1] " " $2
    } END {
        for (n in c) if (c[n] >= 2) printf "%d\t%s\t%s\n", c[n], n, ids[n]
    }' "$TMP/hits.tsv" 2>/dev/null | LC_ALL=C sort -t$'\t' -k1,1nr -k2,2)
    n_multi=$(printf '%s\n' "$multi" | grep -c . || true)
    n_sole=$(awk -F'\t' '{ c[$1]++ } END { for (n in c) if (c[n] == 1) s++; print s + 0 }' "$TMP/hits.tsv" 2>/dev/null)
    if [ "${n_multi:-0}" -gt 0 ]; then
        echo "## attribution caveat (a case with several refused constructs dies again on the next one)"
        echo "   $n_multi of $FAILED failing cases use >= 2 refused constructs; the bucket names only the"
        echo "   FIRST one in source order. Multi-blocker cases (hit count | case | constructs hit):"
        printf '%s\n' "$multi" | awk -F'\t' '{ printf "  %2dx %-32s %s\n", $1, $2, $3 }'
        echo "   ($n_sole failing cases hit exactly one refused construct: there the bucket is the whole story)"
        echo
    fi

    # 逐个模块回答"只映射这个模块够不够"：import 之外是否还踩到别的受阻构造
    echo "## import-std-other: is the import the only wall?"
    awk -F'\t' '
        FNR == NR { hit[$1] = 1; next }
        $2 == "import-std-other" {
            tot++
            if ($1 in hit) { both++; bothl = bothl " " $1 "(" $3 ")" } else solo++
        }
        END {
            printf "   %d of %d import-blocked cases use NO other refused construct", solo + 0, tot + 0
            printf " (there the module mapping is the only wall);\n"
            if (both + 0 > 0) printf "   %d also use refused constructs (a shim alone will NOT pass them):%s\n", both, bothl
        }
    ' "$TMP/hits.tsv" "$ALL"
    echo

    echo "## per-case cause (case | bucket | first line of the diagnostic)"
    printf '%-32s | %-26s | %s\n' "case" "bucket" "first diagnostic line"
    printf -- '---------------------------------+----------------------------+-------------------------\n'
    LC_ALL=C sort -t$'\t' -k1,1 "$ALL" | awk -F'\t' '{
        b = ($2 == "") ? "(compiles)" : $2
        printf "%-32s | %-26s | %s\n", $1, b, $4
    }'
    echo

    echo "# accounting: $NCOMP compiled + $FAILED classified failures = $((NCOMP + FAILED))/$TOTAL cases (each case exactly once)"
    echo "#             bucket counts sum to $SUM = $FAILED failures, $K distinct buckets"
    echo "# cross-check : bash tools/ccself_report.sh --quiet   (compiles must be $NCOMP/$TOTAL)"
    echo
else
    echo "# z: $Z"
    echo "# backend: $BACKEND"
    [ -n "$STALE" ] && echo "# WARNING: backend STALE ($STALE) — buckets describe that binary; rebuild it"
    echo "# commit: $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown), measured at $STARTED"
    printf '%-26s | %-5s | %s\n' "bucket" "cases" "example case"
    printf -- '---------------------------+-------+-----------------------------\n'
    awk -F'\t' '{ printf "%-26s | %-5s | %s\n", $2, $1, $3 }' "$BUCKETS"
    echo "# accounting: $NCOMP compiled + $FAILED classified = $((NCOMP + FAILED))/$TOTAL"
fi

printf 'ccself gaps: failing %d/%d, distinct buckets %d, largest bucket %s\n' "$FAILED" "$TOTAL" "$K" "$LARGEST"
exit 0
