#!/bin/sh
# M3-2 §18 lint gate: L0007 hardcoded secret, L0008 path traversal, L0009 SQL concat.
set -u
cd "$(dirname "$0")/../.." || exit 2
Z="${Z:-./z}"
pass=0; fail=0
ok() { echo "ok   $*"; pass=$((pass+1)); }
bad() { echo "FAIL $*"; fail=$((fail+1)); }

out="$($Z lint tests/lint/bad.z 2>&1)"
rc=$?
if [ "$rc" -eq 0 ]; then ok "z lint exits 0 with warnings"; else bad "z lint rc=$rc"; fi
printf '%s' "$out" | grep -q "L0007" && ok "L0007 hardcoded secret" || bad "L0007 missing"
printf '%s' "$out" | grep -q "L0008" && ok "L0008 path traversal" || bad "L0008 missing"
printf '%s' "$out" | grep -q "L0009" && ok "L0009 SQL concatenation" || bad "L0009 missing"
printf '%s' "$out" | grep -q "lint: 3 warning(s)" && ok "exactly 3 warnings" || bad "unexpected warning count"

out2="$($Z lint tests/lint/good.z 2>&1)"
rc2=$?
if [ "$rc2" -eq 0 ] && ! printf '%s' "$out2" | grep -qE "L000[789]"; then
    ok "clean file: no security-lint false positives"
else bad "clean file warnings: $(printf '%s' "$out2" | tail -2)"; fi

out3="$($Z lint examples/hello.z 2>&1)"
if [ $? -eq 0 ]; then ok "z lint existing example"; else bad "z lint examples/hello.z"; fi

echo "lint tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
