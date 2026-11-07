#!/bin/sh
# M2-12 测试框架 e2e（RFC-0013）：属性/过滤/基准/汇总。
#
#   bash tests/testing/run.sh
#
# a. z test sample.z                -> exit 1，含 FAIL 与 should_panic ok
# b. z test --filter pass sample.z  -> exit 0，test: 1 passed
# c. z test --filter panic sample.z -> exit 0（should_panic 通过）
# d. z test --bench sample.z        -> 含 "bench " 行与 ns/op
# e. z test --filter skip sample.z  -> 含 skip 与 skipped 计数
# f. z test all_pass.z              -> exit 0 + 汇总行
# g. 上述重复 3 次稳定
# 编译器测试模式能力未就绪时报告 BLOCKED（exit 2），不伪造结果。

set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2
export PATH="$ROOT/.toolchain/bin:$PATH"
Z="$ROOT/z"

pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; [ $# -ge 2 ] && [ -n "$2" ] && printf '%s\n' "$2" | sed 's/^/     /' | tail -8; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/z-testing.XXXXXX") || exit 2
trap 'rm -rf "$TMP"' EXIT HUP INT TERM

# 0. BLOCKED 检测：--filter 与汇总行必须存在
"$Z" test --filter zzz tests/testing/all_pass.z >"$TMP/probe.out" 2>&1
probe_rc=$?
if ! grep -q "test:" "$TMP/probe.out"; then
    echo "testing tests: BLOCKED (z test test-mode options/attributes not available)"
    tail -8 "$TMP/probe.out"
    exit 2
fi

# a. 默认运行：1 失败（test_fail_asserts），should_panic 通过，ignore/bench 跳过
"$Z" test tests/testing/sample.z >"$TMP/a.out" 2>"$TMP/a.err"
a_rc=$?
if [ "$a_rc" -eq 1 ] && grep -q "FAIL test_fail_asserts" "$TMP/a.out" &&
    grep -q "ok   test_panic_assert (expected error)" "$TMP/a.out" &&
    grep -q "skip test_skip_ignored" "$TMP/a.out" &&
    grep -q "skip bench_work" "$TMP/a.out"; then
    ok "a: default run (exit 1, FAIL + should_panic ok + skip ignore/bench)"
else
    bad "a: default run" "rc=$a_rc
$(tail -8 "$TMP/a.out")"
fi

# b. --filter pass
"$Z" test --filter pass tests/testing/sample.z >"$TMP/b.out" 2>&1
b_rc=$?
if [ "$b_rc" -eq 0 ] && grep -q "test: 1 passed, 0 failed" "$TMP/b.out"; then
    ok "b: --filter pass (exit 0, 1 passed)"
else
    bad "b: --filter pass" "rc=$b_rc
$(tail -8 "$TMP/b.out")"
fi

# c. --filter panic（should_panic 通过）
"$Z" test --filter panic tests/testing/sample.z >"$TMP/c.out" 2>&1
c_rc=$?
if [ "$c_rc" -eq 0 ] && grep -q "ok   test_panic_assert (expected error)" "$TMP/c.out"; then
    ok "c: --filter panic (should_panic ok, exit 0)"
else
    bad "c: --filter panic" "rc=$c_rc
$(tail -8 "$TMP/c.out")"
fi

# d. --bench
"$Z" test --bench tests/testing/sample.z >"$TMP/d.out" 2>&1
d_rc=$?
if [ "$d_rc" -eq 0 ] && grep -q "^bench bench_work .* ns/op" "$TMP/d.out" &&
    grep -q "bench: 1 benches, 0 failed" "$TMP/d.out"; then
    ok "d: --bench (bench line + ns/op + summary)"
else
    bad "d: --bench" "rc=$d_rc
$(tail -8 "$TMP/d.out")"
fi

# e. --filter skip（#[ignore] 计数）
"$Z" test --filter skip tests/testing/sample.z >"$TMP/e.out" 2>&1
e_rc=$?
if [ "$e_rc" -eq 0 ] && grep -q "skip test_skip_ignored" "$TMP/e.out" &&
    grep -q "1 skipped" "$TMP/e.out"; then
    ok "e: --filter skip (skip line + skipped count)"
else
    bad "e: --filter skip" "rc=$e_rc
$(tail -8 "$TMP/e.out")"
fi

# f. all_pass
"$Z" test tests/testing/all_pass.z >"$TMP/f.out" 2>&1
f_rc=$?
if [ "$f_rc" -eq 0 ] && grep -qE "^test: [0-9]+ passed, 0 failed, 0 skipped$" "$TMP/f.out"; then
    ok "f: all_pass (exit 0 + summary format)"
else
    bad "f: all_pass" "rc=$f_rc
$(tail -8 "$TMP/f.out")"
fi

# g. 稳定性：整套重复 2 次（共 3 次）检查 a/f 输出一致
stable=1
for i in 1 2; do
    "$Z" test tests/testing/sample.z >"$TMP/g$i.out" 2>&1
    if ! grep -q "FAIL test_fail_asserts" "$TMP/g$i.out"; then
        stable=0
    fi
    "$Z" test tests/testing/all_pass.z >"$TMP/gp$i.out" 2>&1
    if ! grep -qE "^test: [0-9]+ passed, 0 failed, 0 skipped$" "$TMP/gp$i.out"; then
        stable=0
    fi
done
if [ "$stable" -eq 1 ]; then
    ok "g: 3x repeated runs stable"
else
    bad "g: repeated runs" "unstable results"
fi

echo
echo "testing tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
exit 0
