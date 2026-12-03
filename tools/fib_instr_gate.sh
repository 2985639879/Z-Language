#!/bin/sh
# **确定性的 fib 指令数门禁**（M3-292）。
#
# 为什么不用毫秒阈值：perf_report 的 min-of-5 会因机器负载/频率抖动 ±20%。
# 这里数的是**生成代码里的指令条数**，与机器快慢完全无关：同一份 zself 生成的二进制
# 逐字节相同，指令数就相同。
#
# 判据：构建固定源码 fib35 → objdump 反汇编 → 找**自递归函数**（call 的目标正好是自己的
# 入口）→ 从入口数到第一条 `ret`。上限 22（参考 zig cc -O2 的 z_fib 是 20 条；本后端
# 22 条里包含 7 字节帧占位 nop 与返回路径的 5 字节 nop，各算 1 条）。
#
# 用法：sh tools/fib_instr_gate.sh [上限，默认 22]
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd) || exit 2
cd "$ROOT" || exit 2
Z="$ROOT/zig-out/bin/z"
LIMIT=${1:-22}
if [ ! -x "$Z" ]; then
    echo "fib-instr-gate: BLOCKED ($Z missing)" >&2
    exit 2
fi
if [ ! -x "$ROOT/zig-out/bin/zself" ]; then
    echo "fib-instr-gate: BLOCKED (zig-out/bin/zself missing; build it first)" >&2
    exit 2
fi
TMP=${TMPDIR:-/tmp}/z-fib-instr.$$
mkdir -p "$TMP" || exit 2
trap 'rm -rf "$TMP"' EXIT HUP INT TERM
cat > "$TMP/fib.z" <<'Z'
module main;
import std.io;
fn fib(n: i64) -> i64 { if (n < 2) { return n; } return fib(n - 1) + fib(n - 2); }
fn main() -> i32 { io.print_int(fib(35)); io.newline(); return 0; }
Z
if ! "$Z" build --cc=self "$TMP/fib.z" -o "$TMP/fib.self" >"$TMP/build.log" 2>&1; then
    echo "fib-instr-gate: FAIL (--cc=self build failed)" >&2
    tail -20 "$TMP/build.log" >&2
    exit 1
fi
chmod +x "$TMP/fib.self" 2>/dev/null
n=$(python3 - "$TMP/fib.self" <<'PY'
import re, subprocess, sys
out = subprocess.check_output(['objdump','-D','-b','binary','-m','i386:x86-64',sys.argv[1]], text=True)
ins = []
for line in out.splitlines():
    m = re.match(r'^\s*([0-9a-f]+):\s+(?:[0-9a-f]{2}\s+)+\s*(.*)$', line)
    if m:
        ins.append((int(m.group(1),16), m.group(2).strip()))
starts = []
for i,(a,t) in enumerate(ins):
    if t.startswith('push') and '%rbp' in t and i+1 < len(ins) and ins[i+1][1].startswith('mov') and '%rsp,%rbp' in ins[i+1][1].replace(' ',''):
        starts.append(a)
for idx,(a,t) in enumerate(ins):
    m = re.match(r'call\s+0x([0-9a-f]+)', t)
    if not m: continue
    tgt = int(m.group(1),16)
    if tgt not in starts: continue
    cands = [s for s in starts if s <= a]
    if not cands: continue
    fs = max(cands)
    if fs != tgt: continue
    cnt = 0
    fi = next(k for k, (aa, _t) in enumerate(ins) if aa == fs)
    for j in range(fi, len(ins)):
        cnt += 1
        if ins[j][1].startswith('ret'):
            print(cnt)
            sys.exit(0)
print(0)
PY
)
if [ -z "$n" ] || [ "$n" = "0" ]; then
    echo "fib-instr-gate: FAIL (could not locate a self-recursive function in the binary)" >&2
    exit 1
fi
if [ "$n" -le "$LIMIT" ]; then
    echo "fib-instr-gate: PASS (fib = $n instructions, limit $LIMIT)"
    exit 0
fi
echo "fib-instr-gate: FAIL (fib = $n instructions > limit $LIMIT)" >&2
exit 1
