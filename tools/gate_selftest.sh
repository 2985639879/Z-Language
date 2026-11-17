#!/bin/bash
# gate_selftest.sh — **门禁的自检**：证明"绝不静默"的**检测逻辑**本身是活的。
#
# 为什么需要它：M3-249/250 发现 `perf_report.sh` 的上限判定因为变量遮蔽**从未执行**。
# 一个门禁"在跑"不等于它"会查"。这里用两个**假后端**验证检测器两个方向都会响：
#   ① 假后端 rc=1 且零输出      → 检测器必须判定为"静默失败"（会红）；
#   ② 假后端 rc=1 打印 E0901    → 检测器必须判定为"具名拒绝"（不会误红）。
# 注意：这里测的是**壳子的判据**（grep E0xxx + rc），不测 Z 后端本身。
#
# 用法：bash tools/gate_selftest.sh        （rc=0 全过）
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 2
Z="$ROOT/zig-out/bin/z"
if [ ! -x "$Z" ]; then
    echo "gate_selftest: $Z not found — run: zig build --prefix ./zig-out" >&2
    exit 2
fi
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT INT TERM

SRC="$ROOT/tests/cases/hello.z"
[ -f "$SRC" ] || { echo "gate_selftest: missing $SRC" >&2; exit 2; }

pass=0
fail=0
ok()  { echo "ok   $1"; pass=$((pass + 1)); }
bad() { echo "FAIL $1"; fail=$((fail + 1)); }

# 判据与 tests/selfhost/run.sh 的门禁 63/84 一致：rc!=0 且日志里没有 E0xxx = 静默失败。
silent() { # $1 = log
    ! grep -qE "error\[E0[0-9]{3}\]|E0[0-9]{3}:" "$1"
}

printf '#!/bin/sh\nexit 1\n' > "$TMP/silent_backend"
printf '#!/bin/sh\necho "selfexpr: error[E0901]: named refusal (fake)"\nexit 1\n' > "$TMP/named_backend"
chmod +x "$TMP/silent_backend" "$TMP/named_backend"

Z_SELF_BACKEND="$TMP/silent_backend" "$Z" build --cc=self "$SRC" -o "$TMP/a.bin" > "$TMP/a.log" 2>&1
if [ "$?" != "0" ] && silent "$TMP/a.log"; then
    ok "silent-detector fires on a backend that fails with zero output (this is what gate 63/84 catch)"
else
    bad "silent-detector did NOT notice a zero-output failure — the never-silent gates are not live"
fi

Z_SELF_BACKEND="$TMP/named_backend" "$Z" build --cc=self "$SRC" -o "$TMP/b.bin" > "$TMP/b.log" 2>&1
if [ "$?" != "0" ] && ! silent "$TMP/b.log"; then
    ok "silent-detector does NOT misfire on a named refusal (no false positives)"
else
    bad "silent-detector misfired on a named refusal"
fi

# ③ 真后端必须能把它编出来 —— 否则上面两条只是"假后端之间的对话"。
Z_SELF_BACKEND="$ROOT/zig-out/bin/zself" "$Z" build --cc=self "$SRC" -o "$TMP/c.bin" > "$TMP/c.log" 2>&1
if [ -x "$TMP/c.bin" ]; then
    ok "the real backend still compiles the probe program (the self-test is not vacuous)"
else
    bad "the real backend could not compile $SRC"
fi

echo "gate_selftest: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
exit 0
