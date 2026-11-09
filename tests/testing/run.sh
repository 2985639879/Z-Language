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
restore_snapshots() {
    if [ -d "$TMP/snap-backup" ]; then
        rm -rf "$ROOT/tests/snapshots"
        cp -R "$TMP/snap-backup" "$ROOT/tests/snapshots" 2>/dev/null || true
    fi
}
trap 'restore_snapshots; rm -rf "$TMP"' EXIT HUP INT TERM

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

# ---------------------------------------------------------------------------
# h-k. 快照测试（M2-26 §19.1.2）
# ---------------------------------------------------------------------------
SNAPDIR="$ROOT/tests/snapshots"
if [ ! -d "$SNAPDIR" ]; then
    bad "h: snapshots dir missing" "$SNAPDIR"
else
    cp -R "$SNAPDIR" "$TMP/snap-backup"

    # h. 正常匹配（3 个测试通过）
    "$Z" test tests/testing/snapshot_test.z >"$TMP/h.out" 2>&1
    h_rc=$?
    if [ "$h_rc" -eq 0 ] && grep -q "test: 3 passed, 0 failed" "$TMP/h.out"; then
        ok "h: snapshot match (text/i64) passes"
    else
        bad "h: snapshot match" "rc=$h_rc
$(tail -8 "$TMP/h.out")"
    fi

    # i. 篡改快照 → 失败 + mismatch 诊断
    printf 'tampered-value' >"$SNAPDIR/m2_text.snap"
    "$Z" test tests/testing/snapshot_test.z >"$TMP/i.out" 2>&1
    i_rc=$?
    if [ "$i_rc" -ne 0 ] && grep -q "snapshot mismatch" "$TMP/i.out"; then
        ok "i: tampered snapshot -> fail + mismatch message"
    else
        bad "i: tampered snapshot" "rc=$i_rc
$(tail -8 "$TMP/i.out")"
    fi
    restore_snapshots

    # j. 删除快照 → 失败 + missing 诊断（含 Z_UPDATE_SNAPSHOTS 提示）
    rm -f "$SNAPDIR/m2_num.snap"
    "$Z" test tests/testing/snapshot_test.z >"$TMP/j.out" 2>&1
    j_rc=$?
    if [ "$j_rc" -ne 0 ] && grep -q "snapshot missing" "$TMP/j.out" &&
        grep -q "Z_UPDATE_SNAPSHOTS=1" "$TMP/j.out"; then
        ok "j: deleted snapshot -> fail + missing message"
    else
        bad "j: deleted snapshot" "rc=$j_rc
$(tail -8 "$TMP/j.out")"
    fi
    restore_snapshots

    # k. Z_UPDATE_SNAPSHOTS=1 写入 → 再次普通运行通过
    printf 'stale-value' >"$SNAPDIR/m2_text.snap"
    Z_UPDATE_SNAPSHOTS=1 "$Z" test tests/testing/snapshot_test.z >"$TMP/k1.out" 2>&1
    k1_rc=$?
    k_val=$(cat "$SNAPDIR/m2_text.snap" 2>/dev/null || true)
    "$Z" test tests/testing/snapshot_test.z >"$TMP/k2.out" 2>&1
    k2_rc=$?
    if [ "$k1_rc" -eq 0 ] && [ "$k2_rc" -eq 0 ] && [ "$k_val" = "hello-snapshot" ]; then
        ok "k: Z_UPDATE_SNAPSHOTS=1 writes then normal run passes"
    else
        bad "k: snapshot update mode" "k1_rc=$k1_rc k2_rc=$k2_rc content='$k_val'
$(tail -8 "$TMP/k1.out")"
    fi
    restore_snapshots
fi


# ---------------------------------------------------------------------------
# l-n. M3-3 fuzz / diff_test / fixture hooks（§19.1）
# ---------------------------------------------------------------------------
"$Z" test tests/testing/fuzz_diff.z >"$TMP/l.out" 2>"$TMP/l.err"
l_rc=$?
if [ "$l_rc" -eq 0 ] && grep -q "test: 5 passed, 0 failed, 0 skipped" "$TMP/l.out" &&
    grep -q "ok   fuzz_ok_add (fuzz)" "$TMP/l.out" &&
    grep -q "ok   fuzz_ok_str (fuzz)" "$TMP/l.out" &&
    grep -q "ok   diff_id (diff)" "$TMP/l.out" &&
    grep -q "ok   diff_str (diff)" "$TMP/l.out" &&
    grep -q "fixture:before_all" "$TMP/l.out" &&
    grep -q "fixture:after_all" "$TMP/l.out" &&
    [ "$(grep -c 'fixture:before_each' "$TMP/l.out")" -eq 5 ]; then
    ok "l: fuzz/diff/fixture hooks pass (5 passed, before/after each)"
else
    bad "l: fuzz/diff/fixture" "rc=$l_rc
$(tail -12 "$TMP/l.out")"
fi

"$Z" test tests/testing/fuzz_fail.z >"$TMP/m.out" 2>"$TMP/m.err"
m_rc=$?
if [ "$m_rc" -eq 1 ] && grep -q "FAIL fuzz_always_panics (fuzz input: x=" "$TMP/m.out" &&
    grep -q "seed=0" "$TMP/m.out" && grep -q "iter=0" "$TMP/m.out" &&
    grep -q "test: 0 passed, 1 failed" "$TMP/m.out"; then
    ok "m: failing fuzz -> exit 1 + minimal input (seed/iter)"
else
    bad "m: failing fuzz" "rc=$m_rc
$(tail -8 "$TMP/m.out")"
fi

"$Z" test tests/testing/diff_fail.z >"$TMP/n.out" 2>"$TMP/n.err"
n_rc=$?
if [ "$n_rc" -eq 1 ] && grep -q "FAIL diff_bad (diff input: x=" "$TMP/n.out" &&
    grep -q "expected=" "$TMP/n.out" && grep -q "actual=" "$TMP/n.out" &&
    grep -q "test: 0 passed, 1 failed" "$TMP/n.out"; then
    ok "n: diff mismatch -> exit 1 + input/expected/actual"
else
    bad "n: diff mismatch" "rc=$n_rc
$(tail -8 "$TMP/n.out")"
fi


# ---------------------------------------------------------------------------
# o. M3-8 并行测试执行（3 pass + 1 fail；jobs=1/4 一致）
# ---------------------------------------------------------------------------
if bash tests/testing/parallel.sh >"$TMP/o.out" 2>&1; then
    ok "o: z test --parallel (3 files pass, fail counted, jobs=1/4 stable)"
else
    bad "o: z test --parallel" "$(tail -12 "$TMP/o.out")"
fi

# ---------------------------------------------------------------------------
# p. M3-37 std.mock 集成（§19.1）：mock 替代函数 + 验证；参数不匹配 -> 失败
# ---------------------------------------------------------------------------
"$Z" run tests/testing/mock_basic.z >"$TMP/p.out" 2>"$TMP/p.err"
p_rc=$?
if [ "$p_rc" -eq 0 ] && grep -q "^mock_basic ok$" "$TMP/p.out"; then
    ok "p: std.mock (mock replaces fn, call count + verify)"
else
    bad "p: std.mock basic" "rc=$p_rc
$(tail -8 "$TMP/p.out")"
fi

"$Z" run tests/testing/mock_mismatch.z >"$TMP/q.out" 2>"$TMP/q.err"
q_rc=$?
if [ "$q_rc" -eq 1 ] && grep -q "expected to fail: mock had a mismatch" "$TMP/q.err"; then
    ok "q: std.mock arg mismatch -> assertion failure (exit 1)"
else
    bad "q: std.mock mismatch" "rc=$q_rc
$(tail -8 "$TMP/q.out")"
fi

echo
echo "testing tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
exit 0
