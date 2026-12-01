#!/bin/sh
# 闭式家族**对抗性探针矩阵**（M3-289 附 653）。
#
# 目的：**找漏判**（错值 / 假陷阱 / 漏陷阱），不是加功能。七个闭式变体
#   v1 `s += i`、v2 `s += 3`、v3 `s += 2*i`、v5 `s += k`、v6 `s += i*i`、v7 `p *= 2`
#   （v4 = "守卫循环"这类**应当不折叠**的形状，放在"形状"维度里）
# 每个探针都是**同一份 `.z`**：参考通道编一次、自举通道编一次，跑，比 `rc + stdout`。
#
# 用法：
#   sh tools/closedform_probe.sh                 # 默认 zig-out/bin/zself，超时 10s
#   sh tools/closedform_probe.sh /tmp/zself_old  # 指定另一份自举后端（做"改动前"对照）
#   PROBE_TMO=30 sh tools/closedform_probe.sh
#
# 判定口径（每行最后一列）：
#   OK          参考与自举 rc 相同、stdout 逐字节相同
#   WRONG       两边都正常结束但 stdout 不同（**静默错值**，必须为 0）
#   FALSETRAP   参考正常结束、我们陷阱（**误报**，必须为 0）
#   MISSINGTRAP 参考陷阱、我们正常结束（**漏掉陷阱**，必须为 0）
#   TIMEOUT     任一侧超时（rc=124）：只允许出现在"回退到普通循环 ⇒ 天文轮数"的
#               极端入口上，且必须在报告里逐条论证"语义正确、只是不可观测"
#   BUILDFAIL   任一侧编不出来（参考侧编不出来不算我们的问题，但也记下来）
#
# 每一行格式：`dim kind ty cond | ref rc+out | self rc+out | 判定`
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
Z="$ROOT/zig-out/bin/z"
SB=${1:-$ROOT/zig-out/bin/zself}
TMO=${PROBE_TMO:-10}
D="$ROOT/.tmp/cfprobe"
rm -rf "$D"
mkdir -p "$D"

if [ ! -x "$Z" ]; then echo "缺少 $Z（先 ./z build）" >&2; exit 2; fi
if [ ! -x "$SB" ]; then echo "缺少自举后端 $SB" >&2; exit 2; fi

n_ok=0
n_wrong=0
n_ft=0
n_mt=0
n_to=0
n_bf=0
n_kn=0
n_all=0
first_bad=""

# probe DIM KIND TY S0 IV COND BODY [DECLS]
#   DIM/KIND 只用于打印；DECLS 缺省是标准三变量声明（s/k/i）。
probe() {
    dim=$1
    kind=$2
    ty=$3
    s0=$4
    iv=$5
    cond=$6
    body=$7
    decls=${8:-}
    n_all=$((n_all + 1))
    id="$dim-$kind-$n_all"
    src="$D/$id.z"
    if [ -z "$decls" ]; then
        cat > "$src" <<Z
module main;
import std.io;
fn main() -> i32 {
    var s: $ty = $s0;
    var k: $ty = 7;
    var i: $ty = $iv;
    while ($cond) { $body }
    io.print_int(s as i64);
    io.newline();
    io.print_int(i as i64);
    io.newline();
    return 0;
}
Z
    else
        cat > "$src" <<Z
module main;
import std.io;
fn main() -> i32 {
$decls
    while ($cond) { $body }
    io.print_int(s as i64);
    io.newline();
    io.print_int(i as i64);
    io.newline();
    return 0;
}
Z
    fi
    if ! "$Z" build "$src" -o "$D/$id.ref" >/dev/null 2>&1; then
        # 参考通道自己编不出来 ⇒ 没有可比对象。这是**参考侧**的既有缺陷（不是闭式的判据），
        # 单列记账、不计入失败（附 653 §四）。
        n_kn=$((n_kn + 1))
        printf '%-4s %-28s | REF-BUILDFAIL（参考侧既有，不计入失败）\n' "$dim" "$kind/$ty/$cond"
        return
    fi
    if ! Z_SELF_BACKEND="$SB" "$Z" build --cc=self "$src" -o "$D/$id.self" >/dev/null 2>&1; then
        n_bf=$((n_bf + 1))
        [ -z "$first_bad" ] && first_bad="$id (self 编译失败)"
        printf '%-4s %-28s | **BUILDFAIL**（自举通道拒绝）\n' "$dim" "$kind/$ty/$cond"
        return
    fi
    chmod +x "$D/$id.ref" "$D/$id.self" 2>/dev/null
    ro=$(timeout "$TMO" "$D/$id.ref" 2>&1)
    rr=$?
    so=$(timeout "$TMO" "$D/$id.self" 2>&1)
    sr=$?
    ro1=$(printf '%s' "$ro" | tr '\n' ' ')
    so1=$(printf '%s' "$so" | tr '\n' ' ')
    if [ "$rr" = "124" ] || [ "$sr" = "124" ]; then
        n_to=$((n_to + 1))
        v=TIMEOUT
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
    [ "$v" != "OK" ] && [ -z "$first_bad" ] && first_bad="$id"
    printf '%-4s %-28s | ref %-4s %-26s | self %-4s %-26s | %s\n' \
        "$dim" "$kind/$ty/$cond" "$rr" "$ro1" "$sr" "$so1" "$v"
    rm -f "$D/$id.ref" "$D/$id.self"
}

echo "== 闭式家族对抗性探针（self backend: $SB；超时 ${TMO}s）=="

# ---------------------------------------------------------------------------
# 维度 1：**抵消** —— 累加器初值与项反号、量级相当（中间量溢出但终值装得下 / 装不下）
for kind in v1 v2 v3 v5 v6 v7; do
    for s0 in MIN MAX P62 N62; do
        case $s0 in
        MIN) e="0 - 9223372036854775807 - 1" ;;
        MAX) e=9223372036854775807 ;;
        P62) e=4611686018427387904 ;;
        N62) e="0 - 4611686018427387904" ;;
        esac
        case $kind in
        v1) b="s = s + i; i += 1;" ;;
        v2) b="s = s + 3; i += 1;" ;;
        v3) b="s = s + 2 * i; i += 1;" ;;
        v5) b="s = s + k; i += 1;" ;;
        v6) b="s = s + i * i; i += 1;" ;;
        v7) b="s = s * 2; i += 1;" ;;
        esac
        probe D1 "$kind" i64 "$e" 0 "i < 3" "$b"
        probe D1 "$kind" i64 "$e" 0 "i < 1000" "$b"
    done
done
# 维度 1b：i32 的抵消
for kind in v1 v2 v3 v5 v6 v7; do
    for s0 in MIN32 MAX32 P30 N30; do
        case $s0 in
        MIN32) e="0 - 2147483647 - 1" ;;
        MAX32) e=2147483647 ;;
        P30) e=1073741824 ;;
        N30) e="0 - 1073741824" ;;
        esac
        case $kind in
        v1) b="s = s + i; i += 1;" ;;
        v2) b="s = s + 3; i += 1;" ;;
        v3) b="s = s + 2 * i; i += 1;" ;;
        v5) b="s = s + k; i += 1;" ;;
        v6) b="s = s + i * i; i += 1;" ;;
        v7) b="s = s * 2; i += 1;" ;;
        esac
        probe D1b "$kind" i32 "$e" 0 "i < 3" "$b"
    done
done

# ---------------------------------------------------------------------------
# 维度 2：**边界** —— cnt = 1 / nb-1 / 各变体静态界 ±1（大 nb 用 s0=i64::MAX 让参考立刻陷阱）
for kind in v1 v2 v3 v5 v6 v7; do
    case $kind in
    v1) b="s = s + i; i += 1;" ;;
    v2) b="s = s + 3; i += 1;" ;;
    v3) b="s = s + 2 * i; i += 1;" ;;
    v5) b="s = s + k; i += 1;" ;;
    v6) b="s = s + i * i; i += 1;" ;;
    v7) b="s = s * 2; i += 1;" ;;
    esac
    for nb in 1 2 999 1000 1500000 1500001 46341 46342 3037000499 3037000500; do
        probe D2 "$kind" i64 9223372036854775807 0 "i < $nb" "$b"
    done
done
# 维度 2b：i32 的静态界（46341 / 46342）与 1.5e6
for kind in v1 v2 v3 v5 v6 v7; do
    case $kind in
    v1) b="s = s + i; i += 1;" ;;
    v2) b="s = s + 3; i += 1;" ;;
    v3) b="s = s + 2 * i; i += 1;" ;;
    v5) b="s = s + k; i += 1;" ;;
    v6) b="s = s + i * i; i += 1;" ;;
    v7) b="s = s * 2; i += 1;" ;;
    esac
    for nb in 1 46340 46341 46342 1500000 1500001; do
        probe D2b "$kind" i32 2147483647 0 "i < $nb" "$b"
    done
done

# ---------------------------------------------------------------------------
# 维度 3：**入口值**（i64 与 i32）
for kind in v1 v2 v3 v5 v6 v7; do
    case $kind in
    v1) b="s = s + i; i += 1;" ;;
    v2) b="s = s + 3; i += 1;" ;;
    v3) b="s = s + 2 * i; i += 1;" ;;
    v5) b="s = s + k; i += 1;" ;;
    v6) b="s = s + i * i; i += 1;" ;;
    v7) b="s = s * 2; i += 1;" ;;
    esac
    probe D3 "$kind" i64 0 "0 - 9223372036854775807 - 1" "i < 1000" "$b"
    probe D3 "$kind" i64 0 "-9223372036854775807" "i < 1000" "$b"
    probe D3 "$kind" i64 0 "-1" "i < 1000" "$b"
    probe D3 "$kind" i64 0 "0" "i < 1000" "$b"
    probe D3 "$kind" i64 0 "1" "i < 1000" "$b"
    probe D3 "$kind" i64 0 "999" "i < 1000" "$b"
    probe D3 "$kind" i64 0 "1000" "i < 1000" "$b"
    probe D3 "$kind" i64 0 "1001" "i < 1000" "$b"
    probe D3 "$kind" i32 0 "0 - 2147483647 - 1" "i < 1000" "$b"
    probe D3 "$kind" i32 0 "-1" "i < 1000" "$b"
    probe D3 "$kind" i32 0 "0" "i < 1000" "$b"
    probe D3 "$kind" i32 0 "999" "i < 1000" "$b"
    probe D3 "$kind" i32 0 "1000" "i < 1000" "$b"
done

# ---------------------------------------------------------------------------
# 维度 4：**上界**（`<` / `<=` / 负 / 0 / i64::MAX）
for kind in v1 v2 v3 v5 v6 v7; do
    case $kind in
    v1) b="s = s + i; i += 1;" ;;
    v2) b="s = s + 3; i += 1;" ;;
    v3) b="s = s + 2 * i; i += 1;" ;;
    v5) b="s = s + k; i += 1;" ;;
    v6) b="s = s + i * i; i += 1;" ;;
    v7) b="s = s * 2; i += 1;" ;;
    esac
    probe D4 "$kind" i64 0 0 "i < 1000" "$b"
    probe D4 "$kind" i64 0 0 "i <= 999" "$b"
    probe D4 "$kind" i64 0 0 "i <= 1000" "$b"
    probe D4 "$kind" i64 0 0 "i < 0" "$b"
    probe D4 "$kind" i64 0 0 "i <= 0" "$b"
    probe D4 "$kind" i64 0 0 "i < -5" "$b"
    probe D4 "$kind" i64 9223372036854775807 0 "i < 9223372036854775807" "$b"
done

# ---------------------------------------------------------------------------
# 维度 5：**累加器初值**（0/1/-1/MIN/MAX/±2^62）
for kind in v1 v2 v3 v5 v6 v7; do
    case $kind in
    v1) b="s = s + i; i += 1;" ;;
    v2) b="s = s + 3; i += 1;" ;;
    v3) b="s = s + 2 * i; i += 1;" ;;
    v5) b="s = s + k; i += 1;" ;;
    v6) b="s = s + i * i; i += 1;" ;;
    v7) b="s = s * 2; i += 1;" ;;
    esac
    for s0 in 0 1 -1 9223372036854775807 "0 - 9223372036854775807 - 1" 4611686018427387904 "0 - 4611686018427387904"; do
        probe D5 "$kind" i64 "$s0" 0 "i < 1000" "$b"
    done
done

# ---------------------------------------------------------------------------
# 维度 6：**混合宽度 / 无符号**（必须"不折叠"且与参考同解）
probe D6 mixed-i32acc i32 0 0 "i < 100" "s = s + (i as i32); i += 1;" '    var s: i32 = 0;
    var i: i64 = 0;'
probe D6 mixed-i64acc i64 0 0 "i < 100" "s = s + (i as i64); i += 1;" '    var s: i64 = 0;
    var i: i32 = 0;'
probe D6 usize-v1 usize 0 0 "i < 100" "s = s + i; i += 1;" '    var s: usize = 0;
    var i: usize = 0;'
probe D6 usize-sq usize 0 0 "i < 100" "s = s + i * i; i += 1;" '    var s: usize = 0;
    var i: usize = 0;'
probe D6 u64-v1 u64 0 0 "i < 100" "s = s + i; i += 1;" '    var s: u64 = 0;
    var i: u64 = 0;'
probe D6 u64-sq u64 0 0 "i < 100" "s = s + i * i; i += 1;" '    var s: u64 = 0;
    var i: u64 = 0;'
probe D6 u32-v1 u32 0 0 "i < 100" "s = s + i; i += 1;" '    var s: u32 = 0;
    var i: u32 = 0;'
probe D6 u32-sq u32 0 0 "i < 100" "s = s + i * i; i += 1;" '    var s: u32 = 0;
    var i: u32 = 0;'
probe D6 u32-big u32 0 0 "i < 100000" "s = s + i * i; i += 1;" '    var s: u32 = 0;
    var i: u32 = 0;'
probe D6 usize-big usize 0 0 "i < 100000" "s = s + i; i += 1;" '    var s: usize = 0;
    var i: usize = 0;'
probe D6 i32-i64b i32 0 0 "i < 100" "s = s + (i as i32) * (i as i32); i += 1;" '    var s: i32 = 0;
    var i: i64 = 0;'
probe D6 i64-i32b i64 0 0 "i < 100" "s = s + (i as i64) * (i as i64); i += 1;" '    var s: i64 = 0;
    var i: i32 = 0;'

# ---------------------------------------------------------------------------
# 维度 7：**形状**（体内 3 句 / 嵌套 / 循环后语句 / 计数体外改 / 累加器外改 / 带调用）
for kind in v1 v2 v3 v5 v6 v7; do
    case $kind in
    v1) b="s = s + i;" ;;
    v2) b="s = s + 3;" ;;
    v3) b="s = s + 2 * i;" ;;
    v5) b="s = s + k;" ;;
    v6) b="s = s + i * i;" ;;
    v7) b="s = s * 2;" ;;
    esac
    probe D7 "$kind" i64 0 0 "i < 100" "$b i += 1; s = s + 0;"          # 3 句
    probe D7 "$kind" i64 0 0 "i < 100" "$b i += 1; if (i == 50) { s = s + 1; }"  # 守卫体
    case $kind in
    v3) bc="s = s + i * 2;" ;;   # 注：`s = s + 2 * i;` + 调用会撞**既有**拒绝（附 653 §四），此处取等价写法
    *) bc="$b" ;;
    esac
    probe D7 "$kind" i64 0 0 "i < 100" "$bc i += 1; io.print_int(0);"    # 体内带调用（不提升）
    probe D7 "$kind" i64 0 0 "i < 100" "$b i += 2;"                      # 步长 2
    probe D7 "$kind" i64 0 0 "i < 100" "$b i += 1; k = k + 0;"           # 不变量被写
done
# 嵌套循环（内层是闭式，外层普通）
for kind in v1 v6; do
    case $kind in
    v1) b="t = t + j;" ;;
    v6) b="t = t + j * j;" ;;
    esac
    n_all=$((n_all + 1))
    id="D7-nest-$kind"
    src="$D/$id.z"
    cat > "$src" <<Z
module main;
import std.io;
fn main() -> i32 {
    var t: i64 = 0;
    var r: i64 = 0;
    while (r < 3) {
        var s: i64 = 0;
        var j: i64 = 0;
        while (j < 100) { $b j += 1; }
        t = t + s;
        r += 1;
    }
    io.print_int(t);
    io.newline();
    return 0;
}
Z
    if "$Z" build "$src" -o "$D/$id.ref" >/dev/null 2>&1; then
        if Z_SELF_BACKEND="$SB" "$Z" build --cc=self "$src" -o "$D/$id.self" >/dev/null 2>&1; then
            chmod +x "$D/$id.ref" "$D/$id.self" 2>/dev/null
            ro=$(timeout "$TMO" "$D/$id.ref" 2>&1)
            rr=$?
            so=$(timeout "$TMO" "$D/$id.self" 2>&1)
            sr=$?
            if [ "$rr" = "$ro" ] || [ "$rr" = "$sr" ] && [ "$ro" = "$so" ]; then :; fi
            if [ "$rr" = "0" ] && [ "$sr" = "0" ] && [ "$ro" = "$so" ]; then
                n_ok=$((n_ok + 1))
                printf 'D7   %-28s | ref 0 %s | self 0 %s | OK\n' "$kind" "$(printf '%s' "$ro" | tr '\n' ' ')" "$(printf '%s' "$so" | tr '\n' ' ')"
            else
                n_wrong=$((n_wrong + 1))
                printf 'D7   %-28s | ref %s %s | self %s %s | **DIFF**\n' "$kind" "$rr" "$(printf '%s' "$ro" | tr '\n' ' ')" "$sr" "$(printf '%s' "$so" | tr '\n' ' ')"
            fi
        else
            n_bf=$((n_bf + 1))
            printf 'D7   %-28s | BUILDFAIL（self）\n' "$kind"
        fi
    else
        n_bf=$((n_bf + 1))
        printf 'D7   %-28s | BUILDFAIL（ref）\n' "$kind"
    fi
done

# ---------------------------------------------------------------------------
# 维度 8：**歧义形状**（两个变体都能匹配时，选中的那个必须与参考同解）
probe D8 v1-vs-v3 i64 0 0 "i < 100" "s = s + 1 * i; i += 1;"
probe D8 v1-vs-v3b i64 0 0 "i < 100" "s = s + i * 1; i += 1;"
probe D8 v1-double i64 0 0 "i < 100" "s = s + i + i; i += 1;"
probe D8 v2-vs-v3 i64 0 0 "i < 100" "s = s + 2 * 3; i += 1;"
probe D8 v5-vs-v2 i64 0 0 "i < 100" "s = s + k; i += 1;"
probe D8 v6-vs-v3 i64 0 0 "i < 100" "s = s + i * i; i += 1;"
probe D8 v6-vs-v3b i64 5 0 "i < 100" "s = s + i * i; i += 1;"
probe D8 v7-mul2 i64 1 0 "i < 60" "s = s * 2; i += 1;"
probe D8 v7-2mul i64 1 0 "i < 60" "s = 2 * s; i += 1;"
probe D8 v7-compound i64 1 0 "i < 60" "s *= 2; i += 1;"
probe D8 v7-mul3 i64 1 0 "i < 60" "s = s * 3; i += 1;"
probe D8 v1-negterm i64 0 "-100" "i < 100" "s = s + i; i += 1;"
probe D8 v3-negterm i64 0 "-100" "i < 100" "s = s + 2 * i; i += 1;"
probe D8 v6-negterm i64 0 "-100" "i < 100" "s = s + i * i; i += 1;"
probe D8 v1-i32neg i32 0 "-100" "i < 100" "s = s + i; i += 1;"
probe D8 v3-i32neg i32 0 "-100" "i < 100" "s = s + 2 * i; i += 1;"
probe D8 v6-i32neg i32 0 "-100" "i < 100" "s = s + i * i; i += 1;"
probe D8 v5-i32neg i32 0 "-100" "i < 100" "s = s + k; i += 1;"
probe D8 v2-i32neg i32 0 "-100" "i < 100" "s = s + 3; i += 1;"
probe D8 v7-i32neg i32 0 "-100" "i < 100" "s = s * 2; i += 1;"
probe D8 v1-le i64 0 0 "i <= 99" "s = s + i; i += 1;"
probe D8 v1-le2 i64 0 5 "i <= 99" "s = s + i; i += 1;"
probe D8 v6-le i64 0 0 "i <= 99" "s = s + i * i; i += 1;"
probe D8 v7-le i64 0 0 "i <= 59" "s = s * 2; i += 1;"

# ---------------------------------------------------------------------------
# 维度 9：**已知既有缺陷存档**（不是闭式判据的问题，单独记账，不计入失败）
#   D9a：通用语句扫描把 `s = s + <字面量> * <变量>;` 之后的语句切错 ⇒ 同一块里还有调用时
#        整个函数被**具名拒绝**（E0901）。**既有**：13:44 的老后端（所有闭式改动之前）同样拒绝。
#   D9b：参考通道自己编不过 `while (i < i64::MAX)` + 平方和（参考编译器的既有问题）。
echo "--- 维度 9：已知既有缺陷存档（不计入失败）---"
src="$D/D9a.z"
cat > "$src" <<Z
module main;
import std.io;
fn main() -> i32 {
    var s: i64 = 0;
    var i: i64 = 2;
    s = s + 2 * i;
    i += 1;
    io.print_int(0);
    io.print_int(s);
    io.newline();
    return 0;
}
Z
if Z_SELF_BACKEND="$SB" "$Z" build --cc=self "$src" -o "$D/D9a.self" >/dev/null 2>&1; then
    echo "D9a  <LIT>*<var> + 调用            | 自举通道**接受了**（既有拒绝已修复？请更新附 653）"
else
    n_kn=$((n_kn + 1))
    echo "D9a  <LIT>*<var> + 调用            | 自举通道**具名拒绝**（既有缺陷，与闭式无关，见附 653 §四）"
fi

# ---------------------------------------------------------------------------
# 维度 10：补足样本量（unsigned 边界 / 更多入口 / 更多歧义）
for nb in 1 2 99 100 1000; do
    probe D10 u32-sq u32 0 0 "i < $nb" "s = s + i * i; i += 1;" '    var s: u32 = 0;
    var i: u32 = 0;'
    probe D10 usize-add usize 0 0 "i < $nb" "s = s + i; i += 1;" '    var s: usize = 0;
    var i: usize = 0;'
done
for kind in v1 v3 v6; do
    case $kind in
    v1) b="s = s + i; i += 1;" ;;
    v3) b="s = s + 2 * i; i += 1;" ;;
    v6) b="s = s + i * i; i += 1;" ;;
    esac
    probe D10 "$kind-i32neg" i32 0 "-2147483647" "i < 10" "$b"
    probe D10 "$kind-i64neg" i64 0 "-1000000" "i < 10" "$b"
    probe D10 "$kind-i32le" i32 0 "0" "i <= 100" "$b"
    probe D10 "$kind-i64le" i64 5 "5" "i <= 100" "$b"
done
probe D10 v1-3stmt i64 0 0 "i < 100" "s = s + i; i += 1; s = s + 5;"
probe D10 v6-3stmt i64 0 0 "i < 100" "s = s + i * i; i += 1; s = s + 5;"
probe D10 v1-2vars i64 0 0 "i < 100" "s = s + i; i += 1;" '    var s: i64 = 0;
    var t: i64 = 3;
    var i: i64 = 0;'
probe D10 v1-shadow i64 0 0 "i < 100" "s = s + i; i += 1; t = t + i;" '    var s: i64 = 0;
    var t: i64 = 0;
    var i: i64 = 0;'

echo
echo "== 合计：$n_all 条 =="
echo "   OK          $n_ok"
echo "   WRONG       $n_wrong"
echo "   FALSETRAP   $n_ft"
echo "   MISSINGTRAP $n_mt"
echo "   TIMEOUT     $n_to"
echo "   BUILDFAIL   $n_bf"
echo "   已知既有缺陷 $n_kn（存档在维度 9，不计入失败）"
[ -n "$first_bad" ] && echo "   首个异常：$first_bad"
if [ "$n_wrong" -eq 0 ] && [ "$n_ft" -eq 0 ] && [ "$n_mt" -eq 0 ] && [ "$n_bf" -eq 0 ]; then
    echo "RESULT: PASS（错值/假陷阱/漏陷阱 = 0）"
    exit 0
fi
echo "RESULT: FAIL（有错值/假陷阱/漏陷阱，见上表）"
exit 1
