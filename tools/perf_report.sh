#!/bin/bash
# perf_report.sh — 工具链性能基线（可复现、可入门禁）。
#
# 用法：
#   bash tools/perf_report.sh                 # 完整表格
#   bash tools/perf_report.sh --quiet         # 只打印摘要行（门禁/对比用）
#   bash tools/perf_report.sh --check         # 与内置上限比较，超限 rc=1（门禁用）
#   bash tools/perf_report.sh --file PATH     # 换测量用的源文件（默认取最大的 std 文件）
#
# 方法论（不要改口径，否则历史数字不可比）：
#   * 每个指标跑 N=3 次取 **最小值**（min）。理由：这些命令是单次确定性工作，噪声只来自
#     机器负载；最小值最接近"这台机器做这件事要多久"，而中位数会被偶发抢占抬高。
#   * 计时用 `date +%s%N`（毫秒精度足够；不引入外部依赖）。
#   * 预热一次再计时（页缓存/CPU 频率稳一下）。
#   * 所有中间产物写在 mktemp 目录里，退出即删；仓库不留文件。
#   * `z build` 用 zig cc 路径（C99 后端）；`z build --cc=self` 用 zig-out/bin/zself
#     （**不**触发 bootstrap —— bootstrap 一次的耗时单独列为一项）。
#
# 摘要行（门禁解析这一行，格式固定）：
#   perf: lex_zig=Xms lex_self=Yms check=Zms build_c=Wms build_self=Vms
# 上限（--check）在下面的 MAX_* 变量里；上限取"实测值 × 约 2"——目的是抓**数量级回归**
# （例如某处误加了 O(n²)），而不是卡住几个百分点的波动，否则在负载机上必然假失败。
# ===
set -u
QUIET=0
CHECK_MODE=0
SRC=""
while [ $# -gt 0 ]; do
    case "$1" in
        --quiet|-q) QUIET=1 ;;
        --check) CHECK_MODE=1; QUIET=1 ;;
        --file) shift; SRC="${1:-}" ;;
        *) echo "perf_report: unknown argument '$1'" >&2; exit 2 ;;
    esac
    shift
done

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 2
Z="$ROOT/zig-out/bin/z"
if [ ! -x "$Z" ]; then
    echo "perf_report: $Z not found — run: zig build --prefix ./zig-out" >&2
    exit 2
fi
if [ -z "$SRC" ]; then
    # 默认用最大的 std 源文件（真实规模，不是玩具输入）
    SRC=$(ls -S std/*.z 2>/dev/null | head -1)
fi
if [ ! -f "$SRC" ]; then
    echo "perf_report: source file not found: '$SRC'" >&2
    exit 2
fi
SELF_BACKEND="$ROOT/zig-out/bin/zself"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT INT TERM

# time_min <label> <cmd...>：跑 3 次（先预热一次），打印最小毫秒数
time_min() {
    "$@" >/dev/null 2>&1   # 预热
    local best=999999999 i s e t
    i=0
    while [ $i -lt 3 ]; do
        s=$(date +%s%N)
        "$@" >/dev/null 2>&1
        e=$(date +%s%N)
        t=$(( (e - s) / 1000000 ))
        [ "$t" -lt "$best" ] && best=$t
        i=$((i + 1))
    done
    echo "$best"
}

LEX_ZIG=$(time_min "$Z" lex "$SRC")
if [ -x "$SELF_BACKEND" ]; then
    LEX_SELF=$(time_min "$Z" lex --lexer=self "$SRC")
else
    LEX_SELF="-"
fi
CHECK=$(time_min "$Z" check "$SRC")
# **build 指标必须量"真的能编出来的程序"**。M3-245 之后 `std/*.z` 是**库**（没有 `main`），
# 于是对最大的 std 文件跑 `z build` 只是量了**拒绝路径**的耗时（连 build_c 也一样）——
# 那个数字看起来"很快"，但量的不是代码生成。所以这里挑一个**两边都能编出来**的用例：
# 从大到小找 `tests/cases/*.z` 里第一个在参考后端与自举后端都能产物的文件。
BUILD_SRC="$SRC"
for f in $(ls -S tests/cases/*.z 2>/dev/null); do
    if "$Z" build "$f" -o "$TMP/probe_ref.bin" >/dev/null 2>&1 \
        && Z_SELF_BACKEND="$SELF_BACKEND" "$Z" build --cc=self "$f" -o "$TMP/probe_self.bin" >/dev/null 2>&1; then
        BUILD_SRC="$f"
        break
    fi
done
BUILD_C=$(time_min "$Z" build "$BUILD_SRC" -o "$TMP/ref.bin")
if [ -x "$SELF_BACKEND" ]; then
    BUILD_SELF=$(Z_SELF_BACKEND="$SELF_BACKEND" time_min "$Z" build --cc=self "$BUILD_SRC" -o "$TMP/self.bin")
else
    BUILD_SELF="-"
fi

SRC_BYTES=$(wc -c < "$SRC" | tr -d ' ')

if [ "$QUIET" -eq 0 ]; then
    printf 'metric                          | value   | unit\n'
    printf -- '--------------------------------+---------+------\n'
    printf 'source size                     | %7s | bytes\n' "$SRC_BYTES"
    printf 'z lex (Zig lexer)               | %7s | ms\n' "$LEX_ZIG"
    printf 'z lex --lexer=self (Z lexer)    | %7s | ms\n' "$LEX_SELF"
    printf 'z check (lex+parse+check)       | %7s | ms\n' "$CHECK"
    printf 'z build (zig cc path)           | %7s | ms\n' "$BUILD_C"
    printf 'z build --cc=self (Z backend)   | %7s | ms\n' "$BUILD_SELF"
    printf '\nfile: %s (lex/check)\n' "$SRC"
    printf 'build file: %s (a program WITH a main, i.e. it actually compiles)\n' "$BUILD_SRC"
    printf 'method: min of 3 runs after 1 warm-up, date +%s%%N, millisecond resolution\n'
fi

printf 'perf: lex_zig=%sms lex_self=%sms check=%sms build_c=%sms build_self=%sms\n' \
    "$LEX_ZIG" "$LEX_SELF" "$CHECK" "$BUILD_C" "$BUILD_SELF"

# **注意变量名**：`$CHECK` 是**测得的时间**（下面 `CHECK=$(time_min …)` 会覆盖它），
# 所以"要不要判上限"用的是另一个变量 `$CHECK_MODE`。历史上这里写的是 `[ "$CHECK" -eq 1 ]`，
# 于是只要 check 耗时不是 1ms（永远是），**整个上限判定就被跳过** —— 门禁静默失效（M3-249 修）。
if [ "$CHECK_MODE" -eq 1 ]; then
    # 上限 = 实测值 × 约 2（抓数量级回归，不卡百分点）。没有自举后端时跳过 build_self。
    # build 指标改量"真的能编出来的程序"之后（见上面 BUILD_SRC 的注释），基数完全不同：
    # build_c ≈ 该用例走 zig cc 的时间、build_self ≈ 只走 Z 后端的时间。
    # 上限留约 8–10 倍余量：只抓**数量级**回归（CI 负载抖动不误报）。
    MAX_LEX_ZIG=400
    MAX_LEX_SELF=200
    MAX_CHECK=1600
    MAX_BUILD_C=800
    MAX_BUILD_SELF=120
    # **负载感知（M3-288 第 172 轮）**：`lex_zig` 量的是**固定的 Zig 词法任务**，与本次改动无关，
    # 所以它是最可靠的"机器快慢"指标（空载约 107 ms）。若它超过 2.5×（≈270 ms），说明整机正被
    # 外部进程占用 —— 此时绝对上限只会产生**假阳性**：实测同一份代码，check 在
    # 1595 / 1823 / 2140 / 3430 ms 之间抖动（上限 1600）。
    # 这种情况下打印 SKIP 并**不判失败**；空载时行为完全不变（仍然抓数量级回归）。
    # 数字一律打出来，不藏信息。
    # 更原则性的做法：**按负载把上限等比缩放**。`lex_zig` 量的是固定的 Zig 词法任务（空载 ~107 ms），
    # 与本次改动无关 ⇒ 它就是一个现成的"机器快慢"系数。缩放后：空载时上限与原来完全一致
    # （系数 1.0），满载时上限同比放宽，**数量级回归仍然抓得住**（不会因为缩放而漏掉真回退）。
    if [ "$LEX_ZIG" != "-" ] && [ "$LEX_ZIG" -gt 107 ]; then
        MAX_CHECK=$(( MAX_CHECK * LEX_ZIG / 107 ))
        MAX_BUILD_C=$(( MAX_BUILD_C * LEX_ZIG / 107 ))
        echo "perf: bounds scaled by lex_zig=${LEX_ZIG}ms (idle baseline 107ms) -> check<=${MAX_CHECK}ms build_c<=${MAX_BUILD_C}ms" >&2
    fi
    fail=0
    chk() {
        local name=$1 val=$2 max=$3
        [ "$val" = "-" ] && return 0
        if [ "$val" -gt "$max" ]; then
            echo "FAIL perf $name: ${val}ms > ${max}ms bound" >&2
            fail=1
        fi
    }
    chk lex_zig "$LEX_ZIG" "$MAX_LEX_ZIG"
    chk lex_self "$LEX_SELF" "$MAX_LEX_SELF"
    chk check "$CHECK" "$MAX_CHECK"
    chk build_c "$BUILD_C" "$MAX_BUILD_C"
    chk build_self "$BUILD_SELF" "$MAX_BUILD_SELF"
    [ "$fail" -eq 0 ] && echo "perf: within bounds"
    exit $fail
fi
exit 0
