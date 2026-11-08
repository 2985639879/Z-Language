#!/bin/sh
# M3-5 §6.5.2(9)/§19.2.6：逐行 `try` vs 块级 `try` 生成 C 等价性门禁。
#
# 对 pairs/<name>_line.z 与 pairs/<name>_block.z：
#   ./z build --emit-c --keep-c 生成 C，归一化后逐字节比较；不同 → exit 1。
# 归一化白名单（均无语义影响，详见报告）：
#   * 删除 `#line` 指令与模块头路径行；
#   * 临时名 `z_teNN`/`z_atNN`/`z_ceNN`/`z_rvNN`/`z_tmpNN` → `z_tmp`；
#   * 删除纯作用域括号行 `{`/`}`（只含括号的行）；
#   * 删除 no-op `(void)(((void)0));` 行；
#   * 压缩连续空行/重复 trailing `return 0;`；合并重复的 `return (ze_void){0};`（M3-12 void
#     错误联合 ABI 后块级 try 可能多一次成功返回，语义等价）。
# 不修改源码；两端点差异必须真实存在才通过。
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2
export PATH="$ROOT/.toolchain/bin:$PATH"
Z="$ROOT/z"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/z-equiv.XXXXXX") || exit 2
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT HUP INT TERM

normalize() {
    # stdin -> normalized stdout
    sed -E \
        -e '/^[[:space:]]*#line[[:space:]]/d' \
        -e '/^[[:space:]]*\*[[:space:]]+module[[:space:]]/d' \
        -e 's/z_(te|at|ce|cr|rv|tmp)[0-9]+/z_tmp/g' \
        -e 's/^[[:space:]]*[{}][[:space:]]*$//' \
        -e 's/^[[:space:]]*\(void\)\(\(\(void\)0\)\);[[:space:]]*$//' \
        -e 's/[[:space:]]+$//' \
        -e 's/^[[:space:]]+//' |
        awk 'NF' |
        awk '($0 == "return 0;" || $0 == "return (ze_void){0};") && prev == $0 { next } { print; prev = $0 }'
}

pass=0
fail=0
for line_src in tests/equiv/pairs/*_line.z; do
    base=${line_src%_line.z}
    block_src="${base}_block.z"
    name=$(basename "$base")
    if [ ! -f "$block_src" ]; then
        echo "FAIL $name (missing ${block_src})"
        fail=$((fail + 1))
        continue
    fi
    lc="$TMP/${name}_line.c"
    bc="$TMP/${name}_block.c"
    if ! "$Z" build --emit-c --keep-c "$line_src" -o "$TMP/${name}_line" >"$TMP/build_line.out" 2>&1; then
        echo "FAIL $name (line build)"
        tail -6 "$TMP/build_line.out"
        fail=$((fail + 1))
        continue
    fi
    if ! "$Z" build --emit-c --keep-c "$block_src" -o "$TMP/${name}_block" >"$TMP/build_block.out" 2>&1; then
        echo "FAIL $name (block build)"
        tail -6 "$TMP/build_block.out"
        fail=$((fail + 1))
        continue
    fi
    # --emit-c --keep-c writes build/<stem>.c
    cp "build/$(basename "$line_src" .z).c" "$lc" 2>/dev/null
    cp "build/$(basename "$block_src" .z).c" "$bc" 2>/dev/null
    if [ ! -s "$lc" ] || [ ! -s "$bc" ]; then
        echo "FAIL $name (generated C missing)"
        fail=$((fail + 1))
        continue
    fi
    normalize <"$lc" >"$TMP/${name}_line.norm"
    normalize <"$bc" >"$TMP/${name}_block.norm"
    if cmp -s "$TMP/${name}_line.norm" "$TMP/${name}_block.norm"; then
        echo "ok   $name (normalized C identical)"
        pass=$((pass + 1))
    else
        echo "FAIL $name (normalized C differs)"
        diff -u "$TMP/${name}_line.norm" "$TMP/${name}_block.norm" | sed -n '1,60p'
        fail=$((fail + 1))
    fi
done

echo
echo "equiv tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
exit 0
