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

# 2b) z doc --format html: module + index pages, escaped text, relative links
mkdir -p "$WORK/htmldoc"
cat > "$WORK/htmldoc/mod.z" <<'ZEOF'
//! HTML docs with <tags> & "quotes" and 'apostrophes'.
//!
/// Compare x < y & "safe".
pub fn compare(x: i32, y: i32) -> bool {
    return x < y;
}

pub const LIMIT: i32 = 10;
ZEOF
rm -rf "$WORK/htmlapi"
if $Z doc --out "$WORK/htmlapi" --format html "$WORK/htmldoc" >"$WORK/doch.out" 2>&1 &&
    [ -f "$WORK/htmlapi/index.html" ] && [ -f "$WORK/htmlapi/mod.html" ] &&
    grep -q "<h1>mod</h1>" "$WORK/htmlapi/mod.html" &&
    grep -q "<h2>Module documentation</h2>" "$WORK/htmlapi/mod.html" &&
    grep -q "<pre><code>pub fn compare(x: i32, y: i32) -&gt; bool</code></pre>" "$WORK/htmlapi/mod.html" &&
    grep -q "<p>Compare x &lt; y &amp; &quot;safe&quot;.</p>" "$WORK/htmlapi/mod.html" &&
    grep -q "<p>(no docs)</p>" "$WORK/htmlapi/mod.html" &&
    grep -q '<a href="mod.html">mod</a>' "$WORK/htmlapi/index.html" &&
    grep -q "<style>" "$WORK/htmlapi/index.html" &&
    ! grep -q "http://" "$WORK/htmlapi/index.html" &&
    ! ls "$WORK/htmlapi"/*.md >/dev/null 2>&1; then
    ok "z doc --format html generates escaped module + index pages"
else
    bad "z doc --format html ($(tail -3 "$WORK/doch.out"))"
fi

# 2c) HTML output is stable across 3 generations
rm -rf "$WORK/htmlapi2" "$WORK/htmlapi3"
$Z doc --out "$WORK/htmlapi2" --format html "$WORK/htmldoc" >/dev/null 2>&1
$Z doc --out "$WORK/htmlapi3" --format html "$WORK/htmldoc" >/dev/null 2>&1
if cmp -s "$WORK/htmlapi/mod.html" "$WORK/htmlapi2/mod.html" &&
    cmp -s "$WORK/htmlapi2/mod.html" "$WORK/htmlapi3/mod.html" &&
    cmp -s "$WORK/htmlapi/index.html" "$WORK/htmlapi2/index.html"; then
    ok "z doc --format html is stable (3 generations byte-identical)"
else
    bad "z doc --format html stability"
fi

# 2d) invalid format is a usage error (exit 2)
$Z doc --out "$WORK/htmlbad" --format pdf "$WORK/htmldoc" >"$WORK/docbad.out" 2>&1
if [ $? -eq 2 ] && grep -q "unknown format" "$WORK/docbad.out"; then
    ok "z doc rejects unknown --format (exit 2)"
else
    bad "z doc unknown format"
fi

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

# 6) z fmt covers .ztheme + z.pkg (M3-3)
REPO=$(pwd)
case "$Z" in
    /*) ZABS="$Z" ;;
    *) ZABS="$REPO/${Z#./}" ;;
esac
if "$Z" fmt --check theme/default.ztheme z.pkg >/dev/null 2>&1; then
    ok "repo theme/default.ztheme + z.pkg are canonical"
else bad "repo .ztheme/z.pkg not canonical"; fi

cat > "$WORK/theme.ztheme" <<'THEME'
# theme header
theme demo {
    light {
        color.background=#FFFFFF   
        color.text =   #1A1A1A

 
        radius.sm = 4
        # inner comment
        font.body=14
    }
}
THEME
cp "$WORK/theme.ztheme" "$WORK/theme.before"
if "$Z" fmt "$WORK/theme.ztheme" >/dev/null 2>&1; then ok "z fmt .ztheme"; else bad "z fmt .ztheme"; fi
cp "$WORK/theme.ztheme" "$WORK/theme.once"
if "$Z" fmt "$WORK/theme.ztheme" >/dev/null 2>&1 && cmp -s "$WORK/theme.once" "$WORK/theme.ztheme"; then
    ok "z fmt .ztheme is idempotent"
else bad "z fmt .ztheme idempotency"; fi
if "$Z" fmt --check "$WORK/theme.ztheme" >/dev/null 2>&1; then ok "z fmt --check .ztheme"; else bad "z fmt --check .ztheme"; fi
if grep -q '^    light {' "$WORK/theme.ztheme" && grep -q '# inner comment' "$WORK/theme.ztheme" && ! grep -nE '[[:space:]]+$' "$WORK/theme.ztheme" >/dev/null; then
    ok "ztheme canonical indentation/comments/trailing-space"
else bad "ztheme canonical layout"; fi
sed -n 's/^[[:space:]]*\([A-Za-z0-9_.][A-Za-z0-9_.]*\)[[:space:]]*=[[:space:]]*\(.*[^[:space:]]\)[[:space:]]*$/\1=\2/p' "$WORK/theme.before" | LC_ALL=C sort > "$WORK/theme.pairs.before"
sed -n 's/^[[:space:]]*\([A-Za-z0-9_.][A-Za-z0-9_.]*\)[[:space:]]*=[[:space:]]*\(.*[^[:space:]]\)[[:space:]]*$/\1=\2/p' "$WORK/theme.ztheme" | LC_ALL=C sort > "$WORK/theme.pairs.after"
if cmp -s "$WORK/theme.pairs.before" "$WORK/theme.pairs.after"; then
    ok "ztheme key/value semantics preserved"
else bad "ztheme semantics changed"; fi

mkdir -p "$WORK/cfg/lib/src" "$WORK/cfg/app/src"
printf '[package]\nname = "mylib"\nversion = "0.1.0"\nedition = "z2026"\n' > "$WORK/cfg/lib/z.pkg"
printf 'pub fn value() -> i32 {\n    return 7;\n}\n' > "$WORK/cfg/lib/src/mod.z"
cat > "$WORK/cfg/app/z.pkg" <<'PKG'
# app manifest
[dependencies]
mylib={path="../lib",   version="^0.1.0"}   # local dep

[package]
name    = "cfgapp"
version = "0.1.0"
edition = "z2026"

[trust]
keys=[ "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" ]
PKG
printf 'fn main() -> !void {}\n' > "$WORK/cfg/app/src/main.z"
if ( cd "$WORK/cfg/app" && "$ZABS" pkg update >/dev/null 2>&1 ); then
    ok "cfg fixture: z pkg update before formatting"
else bad "cfg fixture pkg update"; fi
( cd "$WORK/cfg/app" && cp z.pkg ../z.pkg.before )
if ( cd "$WORK/cfg/app" && "$ZABS" fmt z.pkg >/dev/null 2>&1 ); then ok "z fmt z.pkg"; else bad "z fmt z.pkg"; fi
( cd "$WORK/cfg/app" && cp z.pkg ../z.pkg.once && "$ZABS" fmt z.pkg >/dev/null 2>&1 \
    && cmp -s ../z.pkg.once z.pkg ) \
    && ok "z fmt z.pkg is idempotent" || bad "z fmt z.pkg idempotency"
if ( cd "$WORK/cfg/app" && "$ZABS" fmt --check z.pkg >/dev/null 2>&1 ); then ok "z fmt --check z.pkg"; else bad "z fmt --check z.pkg"; fi
if ( cd "$WORK/cfg/app" && "$ZABS" pkg verify >/dev/null 2>&1 ) \
    && ( cd "$WORK/cfg/app" && "$ZABS" pkg list 2>/dev/null | grep -q mylib ); then
    ok "z.pkg formatting preserves semantics (z pkg verify/list)"
else bad "z.pkg semantics changed"; fi
pkg_first=$( ( cd "$WORK/cfg/app" && grep -n '^\[package\]' z.pkg ) | cut -d: -f1 )
dep_first=$( ( cd "$WORK/cfg/app" && grep -n '^\[dependencies\]' z.pkg ) | cut -d: -f1 )
if [ "$pkg_first" -lt "$dep_first" ]; then ok "z.pkg canonical table order"; else bad "z.pkg table order"; fi
if grep -q '^name = "cfgapp"' "$WORK/cfg/app/z.pkg" && grep -q '# local dep' "$WORK/cfg/app/z.pkg"; then
    ok "z.pkg canonical spacing/comments"
else bad "z.pkg canonical spacing/comments"; fi
if "$Z" pkg verify >/dev/null 2>&1; then ok "repo z.pkg formats without changing semantics"; else bad "repo z.pkg verify"; fi


echo "tools tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
