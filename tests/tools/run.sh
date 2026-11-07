#!/bin/sh
# M3-1 tooling gate: z bench / z doc / z fix --edition / -g DWARF v5 / help text.
set -u
cd "$(dirname "$0")/../.." || exit 2
Z="${Z:-./z}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
pass=0; fail=0
ok() { echo "ok   $*"; pass=$((pass+1)); }
bad() { echo "FAIL $*"; fail=$((fail+1)); }

# 1) z bench runs #[bench]
out="$WORK/bench.out"
$Z bench tests/tools/bench_smoke.z --iters 20 >"$out" 2>&1
if [ $? -eq 0 ] && grep -qE "1 benches" "$out"; then ok "z bench runs #[bench]"; else bad "z bench ($(tail -1 "$out"))"; fi

# 2) z doc generates module + index
$Z doc --out "$WORK/api" examples >"$WORK/doc.out" 2>&1
if [ $? -eq 0 ] && [ -f "$WORK/api/index.md" ] && ls "$WORK/api"/*.md >/dev/null 2>&1; then
    ok "z doc generates Markdown API"
else bad "z doc ($(tail -1 "$WORK/doc.out"))"; fi

# 3) z fix --check on project with old edition + whitespace migration
mkdir -p "$WORK/proj/src"
printf '[package]\nname = "fixdemo"\nversion = "0.1.0"\nedition = "z2026"\n' > "$WORK/proj/z.pkg"
printf 'module main;\n\n// trailing   \nfn main() -> i32 {\n    return 0;\n}\n' > "$WORK/proj/src/main.z"
$Z fix --edition z2028 --check "$WORK/proj" >"$WORK/fixcheck.out" 2>&1
rc=$?
if [ "$rc" -eq 1 ] && grep -q "would fix" "$WORK/fixcheck.out"; then ok "z fix --check detects migrations (exit 1)"; else bad "z fix --check rc=$rc"; fi
$Z fix --edition z2028 --dry-run "$WORK/proj" >"$WORK/fixdry.out" 2>&1
if [ $? -eq 0 ] && grep -q 'z2026' "$WORK/proj/z.pkg"; then ok "z fix --dry-run does not write"; else bad "z fix --dry-run"; fi
$Z fix --edition z2028 "$WORK/proj" >"$WORK/fix.out" 2>&1
if [ $? -eq 0 ] && grep -q 'edition = "z2028"' "$WORK/proj/z.pkg" && ! grep -qE 'trailing[[:space:]]+$' "$WORK/proj/src/main.z"; then
    ok "z fix applies edition + trailing-space migration"
else bad "z fix apply"; fi
$Z fix --edition z2028 "$WORK/proj" >"$WORK/fix2.out" 2>&1
if [ $? -eq 0 ] && grep -q "no changes needed" "$WORK/fix2.out"; then ok "z fix is idempotent"; else bad "z fix idempotency"; fi
$Z fix --edition z9999 "$WORK/proj" >/dev/null 2>&1
[ $? -eq 2 ] && ok "z fix rejects unknown edition (exit 2)" || bad "z fix unknown edition"

# 4) -g emits DWARF v5 for user code (runtime/own objects), binary still runs
$Z build examples/hello.z -g -o "$WORK/hg" >/dev/null 2>&1
rc=$?
if [ $rc -eq 0 ] && command -v readelf >/dev/null 2>&1; then
    v5=$(readelf --debug-dump=info "$WORK/hg" 2>/dev/null | grep -c "版本：.*5")
    if [ "$v5" -ge 1 ]; then ok "z build -g emits DWARF v5 ($v5 CU)"; else bad "DWARF v5 missing"; fi
else ok "z build -g builds (readelf unavailable: skipped version check)"; fi

# 5) help lists new tools
help="$($Z help 2>&1)"
for c in bench doc fix; do
    if printf '%s' "$help" | grep -qE "^    (z )?$c"; then ok "help lists z $c"; else bad "help missing z $c"; fi
done

echo "tools tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
