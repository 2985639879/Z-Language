#!/bin/bash
# ccself_diff.sh — `z build`（参考实现）vs `z build --cc=self`（Z 写的后端）的**差分测试**。
#
# 用法：
#   bash tools/ccself_diff.sh                       # 默认语料：tests/cases/*.z + tests/selfhost/progs/*.z
#   bash tools/ccself_diff.sh --quiet               # 只打印摘要行（门禁用）
#   bash tools/ccself_diff.sh /tmp/gen/*.z          # 指定程序（文件或目录都可以）
#   bash tools/ccself_diff.sh -j 16 --quiet DIR     # 并发数
#   bash tools/ccself_diff.sh --backend /path/zself # 跳过 bootstrap（要求：该二进制**由本树**构建）
#
# 每个程序做四件事：
#   1. 参考实现编译：`z build prog -o ref.bin`；编不过 → `rejected-by-reference`（跳过，不算缺陷）；
#   2. Z 后端编译：`env Z_SELF_BACKEND=<本树现场构建的 zself> PATH=/usr/bin:/bin z build --cc=self`
#      （PATH 里没有 zig → 保证真的没走 C 路径）；编不过且诊断里有 E0901 → `refused-by-ccself`（合格：
#      显式拒绝）；编不过却没有具名 E0901 → `refused-unnamed`（不合格：拒绝必须是**具名的** E0901）；
#   3. 两个产物各跑一次（timeout），比较 **stdout 逐字节** 与 **退出码**；
#   4. 分类：identical | differs（编出来了但行为不同 —— 这就是要抓的"静默错值"）|
#      refused（具名 E0901）| unnamed（拒绝没有具名码）| skipped（参考实现就不收）。
#
# 摘要行（唯一被门禁解析的行，格式固定）：
#   ccself-diff: identical N, differs M, refused K, skipped S
#   M = 行为不同的用例数 + 拒绝但没有具名 E0901 的用例数（两者都是缺陷，都不许出现在门禁里）。
# 紧跟一行（人看的，门禁不解析）：
#   ccself-diff: refused-unnamed U (counted in differs)
#
# 退出码：0 = 跑完（数字齐了，不代表零缺陷）；2 = 工具链/后端缺失或参数错误（**不打印 0 充数**）。
# 环境变量：Z、JOBS（默认 8）、CASE_TIMEOUT（单例秒数，默认 30）、Z_SELF_BUILD_TIMEOUT（默认 120）。
# 不在仓库里留任何产物：全部中间文件都在 mktemp 临时目录里，退出时（含 Ctrl-C）删掉。
# ===
set -u

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd) || exit 2
cd "$ROOT" || exit 2

Z=${Z:-$ROOT/zig-out/bin/z}
JOBS=${JOBS:-8}
# **默认 240 s**（M3-288 第 163 轮）：原来是 30 s，机器上有外部负载时参考侧的 C 编译
# （`zig cc` 编 runtime + 生成 C）会**超时**，于是程序被判 `skipped`；更坏的情况是超时发生在
# 写产物途中，留下**截断的二进制**（能启动、退出 0、输出为空），差分就会把它记成 `differs`。
# 实测：同一份 184 程序语料，30 s 下间歇出现 49~77 个 differs，240 s 下**连续两次**
# `identical 157, differs 0, refused 27, skipped 0`。差分要的是**语义**差异，不是机器快慢。
CASE_TIMEOUT=${CASE_TIMEOUT:-240}
QUIET=0
BACKEND=${CCSELF_BACKEND:-}
ARGS=()
while [ $# -gt 0 ]; do
    case "$1" in
        --quiet|-q) QUIET=1 ;;
        -j|--jobs) shift; JOBS=${1:-8} ;;
        -j*) JOBS=${1#-j} ;;
        --backend) shift; BACKEND=${1:-} ;;
        -h|--help) awk 'NR > 1 { if ($0 ~ /^# ===/) exit; sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
        --) shift; while [ $# -gt 0 ]; do ARGS+=("$1"); shift; done ;;
        -*)
            echo "ccself-diff: unknown option $1 (try --help)" >&2
            exit 2
            ;;
        *) ARGS+=("$1") ;;
    esac
    shift
done

if [ ! -x "$Z" ]; then
    echo "ccself-diff: cannot measure: $Z missing (run: zig build --prefix ./zig-out)" >&2
    exit 2
fi

# 语料：默认 tests/cases/*.z + tests/selfhost/progs/*.z；显式参数可以是文件或目录
CASES=()
if [ ${#ARGS[@]} -eq 0 ]; then
    for f in tests/cases/*.z tests/selfhost/progs/*.z; do
        [ -f "$f" ] && CASES+=("$f")
    done
else
    for a in "${ARGS[@]}"; do
        if [ -d "$a" ]; then
            while IFS= read -r f; do CASES+=("$f"); done < <(find "$a" -maxdepth 1 -name '*.z' -type f | sort)
        elif [ -f "$a" ]; then
            CASES+=("$a")
        else
            echo "ccself-diff: no such file or directory: $a" >&2
            exit 2
        fi
    done
fi
if [ ${#CASES[@]} -eq 0 ]; then
    echo "ccself-diff: no .z programs selected (nothing to differentiate)" >&2
    exit 2
fi

TMP=$(mktemp -d "${TMPDIR:-/tmp}/z-ccself-diff.XXXXXX") || exit 2
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT HUP INT TERM

# --- bootstrap：后端必须由**本树**构建（不是 zig-out/bin/zself 那种可能过期的二进制） --------
if [ -n "$BACKEND" ]; then
    # 绝对化：用例会在自己的临时目录里 cd 之后调用后端，相对路径届时失效。
    case "$BACKEND" in
        /*) : ;;
        *) BACKEND="$PWD/$BACKEND" ;;
    esac
fi
if [ -z "$BACKEND" ]; then
    if ! timeout "${Z_SELF_BUILD_TIMEOUT:-120}" "$Z" build --cc=c selfhost/calc.z -o "$TMP/zself" >"$TMP/backend.log" 2>&1 ||
        [ ! -x "$TMP/zself" ]; then
        echo "ccself-diff: cannot measure: backend bootstrap failed — could not build selfhost/calc.z from this tree" >&2
        sed -n '1,12p' "$TMP/backend.log" >&2
        exit 2
    fi
    BACKEND="$TMP/zself"
elif [ ! -x "$BACKEND" ]; then
    echo "ccself-diff: cannot measure: --backend $BACKEND is not executable" >&2
    exit 2
fi

mkdir -p "$TMP/res" "$TMP/w"
run_one() { # $1 = index, $2 = program path
    local i=$1 prog=$2 name d
    prog=$(CDPATH= cd -- "$(dirname -- "$prog")" && pwd)/$(basename -- "$prog") || return 0
    name=$(basename "$prog")
    d="$TMP/w/$i"
    mkdir -p "$d"
    local rfile="$TMP/res/$i.res"
    # 1) 参考实现
    if ! ( cd "$d" && timeout "$CASE_TIMEOUT" "$Z" build --cc=c "$prog" -o "$d/ref.bin" >"$d/ref.log" 2>&1 ); then
        printf '%s\t%s\t%s\n' "$i" "skipped" "rejected-by-reference" >"$rfile"
        return 0
    fi
    # 2) Z 后端（PATH 里没有 zig cc）
    if ! ( cd "$d" && env Z_SELF_BACKEND="$BACKEND" PATH=/usr/bin:/bin \
            timeout "$CASE_TIMEOUT" "$Z" build --cc=self "$prog" -o "$d/self.bin" >"$d/self.log" 2>&1 ); then
        if grep -q 'E0901' "$d/self.log"; then
            local code
            code=$(sed -n 's/.*\(E0901\).*/\1/p' "$d/self.log" | head -1)
            printf '%s\t%s\t%s\n' "$i" "refused" "${code:-E0901}" >"$rfile"
        else
            printf '%s\t%s\t%s\n' "$i" "unnamed" "$(head -1 "$d/self.log" | cut -c1-100)" >"$rfile"
        fi
        return 0
    fi
    # 3) 行为比较：stdout 逐字节 + 退出码
    chmod +x "$d/ref.bin" "$d/self.bin" 2>/dev/null
    local rr rs
    ( cd "$d" && timeout "$CASE_TIMEOUT" ./ref.bin >"$d/ref.out" 2>"$d/ref.err" ); rr=$?
    ( cd "$d" && timeout "$CASE_TIMEOUT" ./self.bin >"$d/self.out" 2>"$d/self.err" ); rs=$?
    printf '%s\n' "$rr" >"$d/ref.rc"
    printf '%s\n' "$rs" >"$d/self.rc"
    if [ "$rr" = "$rs" ] && cmp -s "$d/ref.out" "$d/self.out"; then
        printf '%s\t%s\t%s\n' "$i" "identical" "stdout+exit $rr" >"$rfile"
    else
        local detail="exit ref=$rr self=$rs"
        if ! cmp -s "$d/ref.out" "$d/self.out"; then
            detail="$detail; stdout $(cmp -l "$d/ref.out" "$d/self.out" 2>/dev/null | wc -l) byte(s) differ: ref='$(head -c 120 "$d/ref.out" | tr '\n' '|')' self='$(head -c 120 "$d/self.out" | tr '\n' '|')'"
        fi
        printf '%s\t%s\t%s\n' "$i" "differs" "$detail" >"$rfile"
    fi
}

i=0
for prog in "${CASES[@]}"; do
    i=$((i + 1))
    run_one "$i" "$prog" &
    while [ "$(jobs -rp | wc -l)" -ge "$JOBS" ]; do wait -n 2>/dev/null || break; done
done
wait

# --- 汇总 -----------------------------------------------------------------------------------
ident=0; differs=0; refused=0; skipped=0; unnamed=0
rows=()
i=0
for prog in "${CASES[@]}"; do
    i=$((i + 1))
    st="?"; dt="no result (worker died)"
    if [ -f "$TMP/res/$i.res" ]; then
        st=$(cut -f2 "$TMP/res/$i.res")
        dt=$(cut -f3- "$TMP/res/$i.res")
    fi
    case "$st" in
        identical) ident=$((ident + 1)) ;;
        differs) differs=$((differs + 1)) ;;
        refused) refused=$((refused + 1)) ;;
        skipped) skipped=$((skipped + 1)) ;;
        unnamed) unnamed=$((unnamed + 1)); differs=$((differs + 1)) ;;
        *) differs=$((differs + 1)) ;;
    esac
    rows+=("$(printf '%-44s %-18s %s' "${prog#$ROOT/}" "$st" "$dt")")
done

if [ "$QUIET" = "0" ]; then
    printf '%-44s %-18s %s\n' "program" "status" "detail"
    printf '%s\n' "----------------------------------------------------------------------------------------------------------------------"
    for r in "${rows[@]}"; do printf '%s\n' "$r"; done
    echo
fi
echo "ccself-diff: identical $ident, differs $differs, refused $refused, skipped $skipped"
echo "ccself-diff: refused-unnamed $unnamed (counted in differs)"
if [ "$differs" -ne 0 ] && [ "$QUIET" = "0" ]; then
    echo
    echo "non-identical (the bad ones):"
    for r in "${rows[@]}"; do
        case "$r" in
            *" identical "*) ;;
            *" skipped "*) ;;
            *" refused "*) ;;
            *) printf '%s\n' "$r" ;;
        esac
    done
fi
exit 0
