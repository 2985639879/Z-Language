#!/bin/sh
# 测量 Z 版 zfmt 在“参考实现认定已格式化”语料上的逐字节幂等率。
# 用法：sh tools/fmt_parity.sh
# 环境：Z=/path/to/z 可覆盖参考 CLI；VERBOSE=1 打印每个 differs/rejected 文件。
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd) || exit 2
cd "$ROOT" || exit 2
Z=${Z:-"$ROOT/zig-out/bin/z"}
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
identical=0
differs=0
rejected=0
clean=0
total=0
for f in tests/cases/*.z examples/*.z; do
    total=$((total + 1))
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
            [ "${VERBOSE:-0}" = 1 ] && echo "differs $f"
        fi
    else
        differs=$((differs + 1))
        rejected=$((rejected + 1))
        [ "${VERBOSE:-0}" = 1 ] && echo "rejected $f: $(head -1 "$TMP/err")"
    fi
done
echo "fmt-parity: identical $identical / differs $differs (reference-formatted $clean / corpus $total; rejected $rejected)"
