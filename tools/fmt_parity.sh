#!/bin/sh
# 测量 Z 版 zfmt 的逐字节对齐率，语料分四组：
#   tests/cases/*.z  examples/*.z  std/algorithms/*.z  tests/negative/*.z
#
# 默认模式（幂等面）：只看“参考实现认定已格式化”的文件（z fmt --check 通过），
#   zfmt 输出必须与原文件逐字节一致；differs / rejected 逐文件列出。
# --double（双 pass 差分）：对语料里**每个**文件（含非规范输入）各跑一遍
#   参考 `z fmt` 与 `zfmt --write`，两路结果必须逐字节一致；一边拒绝另一边接受、
#   或输出不同，都是响亮失败（非零 rc + 差异行）。两边都拒绝记 both-rejected。
#
# 用法：sh tools/fmt_parity.sh [--double]
# 环境：Z=/path/to/z 覆盖参考 CLI；VERBOSE=1 打印非规范跳过项与完整 diff。
# 退出：0 全部一致；1 存在差异；2 环境错误。
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd) || exit 2
cd "$ROOT" || exit 2
Z=${Z:-"$ROOT/zig-out/bin/z"}
DOUBLE=0
if [ "${1:-}" = "--double" ]; then
    DOUBLE=1
elif [ $# -gt 0 ]; then
    echo "usage: sh tools/fmt_parity.sh [--double]" >&2
    exit 2
fi
if [ ! -x "$Z" ]; then
    echo "fmt-parity: missing reference CLI: $Z" >&2
    exit 2
fi
TMP=$(mktemp -d "${TMPDIR:-/tmp}/z-fmt-parity.$$.XXXXXX") || exit 2
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT HUP INT TERM
if ! "$Z" build selfhost/fmt.z -o "$TMP/zfmt" >"$TMP/build.log" 2>&1; then
    echo "fmt-parity: failed to build selfhost/fmt.z" >&2
    tail -30 "$TMP/build.log" >&2
    exit 2
fi

t_identical=0
t_differs=0
t_rejected=0
t_clean=0
t_total=0
t_bothrej=0

# run_set <name> <files...>
run_set() {
    name=$1
    shift
    identical=0
    differs=0
    rejected=0
    clean=0
    total=0
    bothrej=0
    for f in "$@"; do
        [ -e "$f" ] || continue
        total=$((total + 1))
        if [ "$DOUBLE" = 1 ]; then
            cp "$f" "$TMP/ref.z"
            cp "$f" "$TMP/z.z"
            "$Z" fmt "$TMP/ref.z" >"$TMP/ref.log" 2>&1
            rrc=$?
            "$TMP/zfmt" --write "$TMP/z.z" >"$TMP/z.out" 2>"$TMP/z.err"
            zrc=$?
            if [ "$rrc" -eq 0 ] && [ "$zrc" -eq 0 ]; then
                if cmp -s "$TMP/ref.z" "$TMP/z.z"; then
                    identical=$((identical + 1))
                else
                    differs=$((differs + 1))
                    echo "DOUBLE-DIFF $f (reference fmt vs zfmt outputs differ)"
                    diff -u "$TMP/ref.z" "$TMP/z.z" | head -40 | sed 's/^/    /'
                fi
            elif [ "$rrc" -ne 0 ] && [ "$zrc" -ne 0 ]; then
                bothrej=$((bothrej + 1))
            else
                differs=$((differs + 1))
                if [ "$rrc" -eq 0 ]; then
                    echo "DOUBLE-DIFF $f (reference accepted, zfmt rejected rc=$zrc)"
                    head -3 "$TMP/z.err" | sed 's/^/    /'
                else
                    echo "DOUBLE-DIFF $f (reference rejected rc=$rrc, zfmt accepted)"
                    head -3 "$TMP/ref.log" | sed 's/^/    /'
                fi
            fi
            continue
        fi
        if ! "$Z" fmt --check "$f" >/dev/null 2>&1; then
            [ "${VERBOSE:-0}" = 1 ] && echo "not-reference-formatted $f"
            continue
        fi
        clean=$((clean + 1))
        if "$TMP/zfmt" "$f" >"$TMP/out.z" 2>"$TMP/err"; then
            if cmp -s "$f" "$TMP/out.z"; then
                identical=$((identical + 1))
            else
                differs=$((differs + 1))
                echo "differs $f"
                if [ "${VERBOSE:-0}" = 1 ]; then
                    diff -u "$f" "$TMP/out.z" | head -40 | sed 's/^/    /'
                fi
            fi
        else
            differs=$((differs + 1))
            rejected=$((rejected + 1))
            echo "rejected $f: $(head -1 "$TMP/err")"
        fi
    done
    if [ "$DOUBLE" = 1 ]; then
        echo "fmt-parity[double] $name: identical $identical / differs $differs (both-rejected $bothrej / corpus $total)"
    else
        echo "fmt-parity $name: identical $identical / differs $differs (reference-formatted $clean / corpus $total; rejected $rejected)"
    fi
    t_identical=$((t_identical + identical))
    t_differs=$((t_differs + differs))
    t_rejected=$((t_rejected + rejected))
    t_clean=$((t_clean + clean))
    t_total=$((t_total + total))
    t_bothrej=$((t_bothrej + bothrej))
}

run_set tests/cases tests/cases/*.z
run_set examples examples/*.z
run_set std/algorithms std/algorithms/*.z
run_set tests/negative tests/negative/*.z

if [ "$DOUBLE" = 1 ]; then
    echo "fmt-parity[double]: identical $t_identical / differs $t_differs (both-rejected $t_bothrej / corpus $t_total)"
else
    echo "fmt-parity: identical $t_identical / differs $t_differs (reference-formatted $t_clean / corpus $t_total; rejected $t_rejected)"
fi
[ "$t_differs" -eq 0 ] || exit 1
exit 0
