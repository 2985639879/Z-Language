#!/bin/sh
# M3-4 §19.1/§19.2 覆盖率 e2e：
#   * z build --coverage 运行后 Z_COVERAGE_FILE 含全部函数，调用 count>=1、未调用 0；
#   * 两次运行追加后按 (c_name,file,line) 求和合并；
#   * z test --coverage 的 per-test 数据合并；
#   * 默认（无 --coverage）生成 C 不含 z_cov 符号。
# 若 Lead 的 main.zig --coverage 尚未接线 → BLOCKED exit 2，不伪造结果。
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2
export PATH="$ROOT/.toolchain/bin:$PATH"
Z="$ROOT/z"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/z-coverage.XXXXXX") || exit 2
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT HUP INT TERM

pass=0; fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; [ $# -ge 2 ] && [ -n "$2" ] && printf '%s\n' "$2" | sed 's/^/     /' | tail -10; }

# 0. BLOCKED probe（CLI 未接线时明确报告，不伪造）
"$Z" build --coverage tests/coverage/cov_prog.z -o "$TMP/probe" >"$TMP/probe.out" 2>&1
probe_rc=$?
if [ "$probe_rc" -ne 0 ]; then
    if grep -qi "unknown option\|unrecognized\|invalid option" "$TMP/probe.out"; then
        echo "coverage tests: BLOCKED (main.zig --coverage 尚未接线)"
        tail -5 "$TMP/probe.out"
        exit 2
    fi
    bad "probe build --coverage" "$(tail -8 "$TMP/probe.out")"
    echo "coverage tests: $pass passed, $fail failed"
    exit 1
fi

# 1. 正常程序覆盖：调用/未调用函数 + 格式
"$Z" build --coverage tests/coverage/cov_prog.z -o "$TMP/prog" >"$TMP/build1.out" 2>&1 || { bad "build cov_prog" "$(tail -8 "$TMP/build1.out")"; }
COV="$TMP/prog.cov"
Z_COVERAGE_FILE="$COV" "$TMP/prog" >"$TMP/prog.out" 2>"$TMP/prog.err"
prog_rc=$?
if [ "$prog_rc" -eq 0 ] && grep -q "^used$" "$TMP/prog.out" && [ -f "$COV" ]; then
    ok "coverage prog runs and writes Z_COVERAGE_FILE"
else
    bad "coverage prog run" "rc=$prog_rc
$(tail -8 "$TMP/prog.err")"
fi
if grep -q '^z_used	1	' "$COV" && grep -q '^z_never	0	' "$COV" && grep -q '^z_main	1	' "$COV"; then
    ok "called count>=1 / uncalled count=0 / main count=1"
else
    bad "coverage counts" "$(sort "$COV" | tail -20)"
fi
if awk -F'\t' 'NF != 4 { exit 1 }' "$COV"; then
    ok "format c_name<TAB>count<TAB>file<TAB>line"
else
    bad "coverage line format" "$(head -5 "$COV")"
fi

# M3-6 line records: @L<TAB>file<TAB>line<TAB>count; covered line>=1, unexecuted=0.
if grep -q '^@L	' "$COV" &&
    awk -F'\t' '$1=="@L" && $4>=1 { found=1 } END { exit found ? 0 : 1 }' "$COV" &&
    awk -F'\t' '$1=="@L" && $4==0 { found=1 } END { exit found ? 0 : 1 }' "$COV"; then
    ok "line records @L: covered>=1 and unexecuted=0 present"
else
    bad "line coverage records" "$(grep '^@L' "$COV" | head -15)"
fi
if awk -F'\t' '$1=="@L" && NF != 4 { exit 1 }' "$COV"; then
    ok "line format @L<TAB>file<TAB>line<TAB>count"
else
    bad "line record format" "$(grep '^@L' "$COV" | head -5)"
fi

# M3-7 branch records: @B<TAB>file<TAB>line<TAB>true / @N<TAB>file<TAB>line<TAB>total.
# cov_prog.z: if true line26 true=1,total=1; if false line31 true=0,total=1;
# while line37 true=2,total=3; for-in line44 true=3,total=3.
if grep -qE '^@B	.*cov_prog\.z	32	1$' "$COV" &&
    grep -qE '^@N	.*cov_prog\.z	32	1$' "$COV" &&
    grep -qE '^@B	.*cov_prog\.z	37	0$' "$COV" &&
    grep -qE '^@N	.*cov_prog\.z	37	1$' "$COV" &&
    grep -qE '^@B	.*cov_prog\.z	43	2$' "$COV" &&
    grep -qE '^@N	.*cov_prog\.z	43	3$' "$COV" &&
    grep -qE '^@B	.*cov_prog\.z	50	3$' "$COV" &&
    grep -qE '^@N	.*cov_prog\.z	50	3$' "$COV" &&
    awk -F'\t' '$1=="@N" && $4==0 { found=1 } END { exit found ? 0 : 1 }' "$COV"; then
    ok "branch records @B/@N: if true/false, while iterations, for-in"
else
    bad "branch coverage records" "$(grep -E '^@B|^@N' "$COV" | head -20)"
fi
if awk -F'\t' '$1=="@B" || $1=="@N" { if (NF != 4) exit 1 }' "$COV"; then
    ok "branch format @B/@N<TAB>file<TAB>line<TAB>count"
else
    bad "branch record format" "$(grep -E '^@B|^@N' "$COV" | head -5)"
fi
# 条件只求值一次：cond_true 有副作用打印，必须只出现 1 次。
if [ "$(grep -c '^cond_true$' "$TMP/prog.out")" -eq 1 ]; then
    ok "if condition evaluated exactly once (side-effect marker)"
else
    bad "if condition single evaluation" "cond_true count=$(grep -c '^cond_true$' "$TMP/prog.out")"
fi

# 2. 两次运行追加 + runner 合并（按 name/file/line 求和）
Z_COVERAGE_FILE="$COV" "$TMP/prog" >/dev/null 2>&1
if awk -F'\t' '$1=="z_used" { s += $2 } END { exit s == 2 ? 0 : 1 }' "$COV"; then
    ok "two runs append; merge by name sums count (z_used=2)"
else
    bad "append merge" "$(grep '^z_used' "$COV")"
fi

# 3. z test --coverage：两个测试文件的二进制追加到 cwd/z-cov.txt（runner 合并）
COVT="$TMP/z-cov.txt"
test_rc=0
for f in "$ROOT/tests/coverage/cov_test.z" "$ROOT/tests/coverage/cov_test2.z"; do
    ( cd "$TMP" && "$Z" test --coverage "$f" ) >>"$TMP/test.out" 2>>"$TMP/test.err" || test_rc=1
done
if [ "$test_rc" -eq 0 ] && grep -q "test: 2 passed" "$TMP/test.out" && grep -q "test: 1 passed" "$TMP/test.out"; then
    ok "z test --coverage runs per-file (3 tests passed, 2 binaries merged)"
else
    bad "z test --coverage" "rc=$test_rc
$(tail -10 "$TMP/test.out")
$(tail -5 "$TMP/test.err")"
fi
if grep -q '^z_helper_called	' "$COVT" && grep -q '^z_helper_unused	0	' "$COVT" &&
    grep -q '^z_helper_two	1	' "$COVT" && grep -q '^z_test_three	1	' "$COVT"; then
    ok "test-mode coverage merged: called helpers>=1, unused=0, both files present"
else
    bad "test-mode coverage counts" "$(sort "$COVT" 2>/dev/null | tail -20)"
fi
# tooling report 接口（Lead/tooling 接线；失败不阻断覆盖率数据断言）
if (cd "$TMP" && "$Z" coverage report --summary "$COVT") >"$TMP/report.out" 2>"$TMP/report.err"; then
    ok "z coverage report reads merged data"
else
    bad "z coverage report" "$(tail -5 "$TMP/report.out" "$TMP/report.err" 2>/dev/null)"
fi

# 4. 默认关闭：生成 C 无 z_cov 符号（code_size 不受影响）
"$Z" build --emit-c tests/coverage/cov_prog.z -o "$TMP/prog_plain" >"$TMP/plain.out" 2>&1
if [ -f build/cov_prog.c ] && ! grep -q "z_cov_counts\|z_cov_dump" build/cov_prog.c; then
    ok "default build has no coverage instrumentation"
else
    bad "default build instrumentation" "$(grep -c z_cov build/cov_prog.c 2>/dev/null || true)"
fi

echo
echo "coverage tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
exit 0
