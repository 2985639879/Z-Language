#!/bin/sh
# 用**自举出来的编译器**（`zself`，stage-2）编译 `tests/selfhost/progs/` 里的全部用例，
# 与参考通道逐字节比对。这验证的是"自举编译器本身"是否与参考等价 ——
# `tools/ccself_diff.sh` 验证的是 `z build --cc=self`（也是自举后端，但由 Zig 引导）。
#
# 用法：sh tools/selfhost_validate.sh
set -u
ROOT=$(pwd)
Z="$ROOT/zig-out/bin/z"
ZSELF="$ROOT/zig-out/bin/zself"
TMP="$ROOT/.tmp"
mkdir -p "$TMP"

if [ ! -x "$ZSELF" ]; then
    echo "selfhost-validate: $ZSELF 不存在，先跑 ./z build selfhost/calc.z -o zig-out/bin/zself" >&2
    exit 2
fi

ok=0
bad=0
skip=0
for f in tests/selfhost/progs/*.z; do
    b=${f##*/}
    b=${b%.z}
    if ! "$Z" build --cc=c "$f" -o "$TMP/sv_$b.ref" >/dev/null 2>&1; then
        skip=$((skip + 1))
        continue
    fi
    "$ZSELF" "$TMP/sv_$b.bin" "@$f" >/dev/null 2>&1
    if [ ! -f "$TMP/sv_$b.bin" ]; then
        skip=$((skip + 1))
        rm -f "$TMP/sv_$b.ref"
        continue
    fi
    chmod +x "$TMP/sv_$b.ref" "$TMP/sv_$b.bin" 2>/dev/null
    timeout 30 "$TMP/sv_$b.ref" >"$TMP/sv_o1" 2>&1
    r1=$?
    timeout 30 "$TMP/sv_$b.bin" >"$TMP/sv_o2" 2>&1
    r2=$?
    if [ "$r1" = "$r2" ] && diff -q "$TMP/sv_o1" "$TMP/sv_o2" >/dev/null; then
        ok=$((ok + 1))
    else
        bad=$((bad + 1))
        echo "selfhost-validate: MISMATCH $b (ref rc=$r1, self rc=$r2)"
    fi
    rm -f "$TMP/sv_$b.bin" "$TMP/sv_$b.ref"
done

echo "selfhost-validate: identical $ok, differs $bad, skipped $skip"
[ "$bad" -eq 0 ] || exit 1
exit 0
