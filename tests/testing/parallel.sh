#!/bin/sh
# M3-8 §19.1.1：z test --parallel e2e：
#   * 3 个通过文件 + 1 个失败文件：汇总 passed=3 failed=1；
#   * 输出按文件确定顺序（CLI 参数顺序/稳定排序）；
#   * jobs=1 与 jobs=4 结果一致（只归一化 parallel: jobs= 行）；
#   * 失败文件不影响其他文件（默认 keep-going）。
# 若 main.zig --parallel/--jobs 尚未接线 → BLOCKED exit 2，不伪造。
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2
export PATH="$ROOT/.toolchain/bin:$PATH"
Z="$ROOT/z"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/z-parallel.XXXXXX") || exit 2
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT HUP INT TERM

pass=0; fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; [ $# -ge 2 ] && [ -n "$2" ] && printf '%s\n' "$2" | sed 's/^/     /' | tail -12; }

FILES="tests/testing/parallel_a.z tests/testing/parallel_b.z tests/testing/parallel_c.z tests/testing/parallel_fail.z"

# 0. CLI 探测
"$Z" test --parallel --jobs 2 $FILES >"$TMP/probe.out" 2>"$TMP/probe.err"
probe_rc=$?
if grep -qi "unknown option\|unrecognized\|invalid option" "$TMP/probe.out" "$TMP/probe.err"; then
    echo "parallel tests: BLOCKED (main.zig --parallel/--jobs 尚未接线)"
    tail -4 "$TMP/probe.out" "$TMP/probe.err" 2>/dev/null
    exit 2
fi

# 1. 默认 keep-going：4 文件，3 pass + 1 fail
if [ "$probe_rc" -eq 1 ] &&
    grep -q "test: 3 passed, 1 failed" "$TMP/probe.out" &&
    grep -q "parallel: jobs=2 files=4" "$TMP/probe.out" &&
    grep -q "parallel-a-ran" "$TMP/probe.out" &&
    grep -q "parallel-b-ran" "$TMP/probe.out" &&
    grep -q "parallel-c-ran" "$TMP/probe.out" &&
    grep -q "parallel_fail.z" "$TMP/probe.out"; then
    ok "parallel: 3 passed/1 failed, all files executed, jobs=2 files=4"
else
    bad "parallel summary" "rc=$probe_rc
$(tail -20 "$TMP/probe.out")
$(tail -8 "$TMP/probe.err")"
fi

# 2. 输出按文件确定性顺序（a,b,c,fail 的首次出现单调）
order=$(grep -n -oE 'parallel_[a-z]+\.z' "$TMP/probe.out" | awk -F: '!seen[$2]++ {print $2}' | tr '\n' ' ')
if [ "$order" = "parallel_a.z parallel_b.z parallel_c.z parallel_fail.z " ]; then
    ok "parallel output deterministic file order (a,b,c,fail)"
else
    bad "parallel output order" "order=$order"
fi

# 3. jobs=1 与 jobs=4 结果一致（归一化 jobs= 行）
for j in 1 4; do
    "$Z" test --parallel --jobs "$j" $FILES >"$TMP/j$j.out" 2>"$TMP/j$j.err"
    echo "rc=$?" >>"$TMP/j$j.out"
    sed -E 's/^parallel: jobs=[0-9]+ files=/parallel: jobs=J files=/' "$TMP/j$j.out" >"$TMP/j$j.norm"
done
if cmp -s "$TMP/j1.norm" "$TMP/j4.norm"; then
    ok "jobs=1 and jobs=4 outputs identical (normalized jobs line)"
else
    bad "jobs=1 vs jobs=4" "$(diff -u "$TMP/j1.norm" "$TMP/j4.norm" | head -20)"
fi

echo
echo "parallel tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
exit 0
