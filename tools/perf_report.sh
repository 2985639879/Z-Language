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
CHECK=0
SRC=""
while [ $# -gt 0 ]; do
    case "$1" in
        --quiet|-q) QUIET=1 ;;
        --check) CHECK=1; QUIET=1 ;;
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
BUILD_C=$(time_min "$Z" build "$SRC" -o "$TMP/ref.bin")
if [ -x "$SELF_BACKEND" ]; then
    BUILD_SELF=$(Z_SELF_BACKEND="$SELF_BACKEND" time_min "$Z" build --cc=self "$SRC" -o "$TMP/self.bin")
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
    printf '\nfile: %s\n' "$SRC"
    printf 'method: min of 3 runs after 1 warm-up, date +%s%%N, millisecond resolution\n'
fi

printf 'perf: lex_zig=%sms lex_self=%sms check=%sms build_c=%sms build_self=%sms\n' \
    "$LEX_ZIG" "$LEX_SELF" "$CHECK" "$BUILD_C" "$BUILD_SELF"

if [ "$CHECK" -eq 1 ]; then
    # 上限 = 实测值 × 约 2（抓数量级回归，不卡百分点）。没有自举后端时跳过 build_self。
    MAX_LEX_ZIG=400
    MAX_LEX_SELF=200
    MAX_CHECK=1600
    MAX_BUILD_C=3000
    MAX_BUILD_SELF=800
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
