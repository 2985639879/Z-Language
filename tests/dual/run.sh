#!/bin/sh
# M3-5 §19.2.9：ReleaseSafe vs ReleaseFast 双模式差分门禁。
#
# 对 tests/dual/*.z 分别构建 -O ReleaseSafe / -O ReleaseFast，以相同输入运行：
#   * stdout 必须逐字节一致；
#   * 退出码必须一致；
#   * panic 行为一致（是否 panic + panic 消息；路径/行号/地址归一化）。
# 含检查/溢出/越界 panic、catch、泛型/dyn 用例；不设性能门禁。
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2
export PATH="$ROOT/.toolchain/bin:$PATH"
Z="$ROOT/z"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/z-dual.XXXXXX") || exit 2
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT HUP INT TERM

normalize_panic() {
    # Extract panic message, drop source path/line and hex addresses.
    grep -o 'z panic:.*' "$1" 2>/dev/null | head -1 |
        sed -E -e 's#([^ :]+\.z):[0-9]+(:[0-9]+)?#<src>#g' \
               -e 's/0x[0-9a-fA-F]+/0xADDR/g' \
               -e 's/[0-9]+:[0-9]+/<line>/g'
}

pass=0
fail=0
for src in tests/dual/*.z; do
    name=$(basename "$src" .z)
    safe="$TMP/${name}_safe"
    fast="$TMP/${name}_fast"
    if ! "$Z" build -O ReleaseSafe "$src" -o "$safe" >"$TMP/${name}_safe.build" 2>&1; then
        echo "FAIL $name (ReleaseSafe build)"
        tail -8 "$TMP/${name}_safe.build"
        fail=$((fail + 1))
        continue
    fi
    if ! "$Z" build -O ReleaseFast "$src" -o "$fast" >"$TMP/${name}_fast.build" 2>&1; then
        echo "FAIL $name (ReleaseFast build)"
        tail -8 "$TMP/${name}_fast.build"
        fail=$((fail + 1))
        continue
    fi
    sh -c '"$1" >"$2" 2>"$3"' _ "$safe" "$TMP/${name}_s.out" "$TMP/${name}_s.err" 2>/dev/null
    src_rc=$?
    sh -c '"$1" >"$2" 2>"$3"' _ "$fast" "$TMP/${name}_f.out" "$TMP/${name}_f.err" 2>/dev/null
    fast_rc=$?
    if ! cmp -s "$TMP/${name}_s.out" "$TMP/${name}_f.out"; then
        echo "FAIL $name (stdout differs)"
        diff -u "$TMP/${name}_s.out" "$TMP/${name}_f.out" | sed -n '1,30p'
        fail=$((fail + 1))
        continue
    fi
    if [ "$src_rc" -ne "$fast_rc" ]; then
        echo "FAIL $name (exit code: safe=$src_rc fast=$fast_rc)"
        fail=$((fail + 1))
        continue
    fi
    normalize_panic "$TMP/${name}_s.err" >"$TMP/${name}_s.panic"
    normalize_panic "$TMP/${name}_f.err" >"$TMP/${name}_f.panic"
    if ! cmp -s "$TMP/${name}_s.panic" "$TMP/${name}_f.panic"; then
        echo "FAIL $name (panic differs)"
        echo "  safe: $(cat "$TMP/${name}_s.panic")"
        echo "  fast: $(cat "$TMP/${name}_f.panic")"
        fail=$((fail + 1))
        continue
    fi
    if [ -s "$TMP/${name}_s.panic" ]; then
        echo "ok   $name (rc=$src_rc, panic='$(cat "$TMP/${name}_s.panic")', stdout identical)"
    else
        echo "ok   $name (rc=$src_rc, no panic, stdout identical)"
    fi
    pass=$((pass + 1))
done

echo
echo "dual tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
exit 0
