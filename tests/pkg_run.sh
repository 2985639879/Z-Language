#!/bin/sh
# M2-8 package-manager end-to-end gate (RFC-0008).
#
# Covers the offline package loop with two fixtures (tests/pkg/fixtures/):
#   add -> list -> verify -> audit -> sbom -> publish --dry-run
#   -> cross-package build/run (`import mylib.util; import mylib.math.add;`)
# and the negative paths:
#   tampered dependency -> verify fails -> update restores
#   yank/deprecate -> offline exit 2
#   add <nonexistent> -> clear error
#   dependency version constraint mismatch -> error
#   manifest syntax error -> error
#
# Usage:
#   sh tests/pkg_run.sh            # CI gate
#   sh tests/pkg_run.sh --keep     # keep temp work dir for debugging
#
# Fixtures are templates: everything runs on a temp copy, the repo is not modified.
# If `z pkg` is not implemented yet the script reports BLOCKED (exit 2) and does
# not fabricate results.

set -u

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd) || exit 2
cd "$ROOT" || exit 2

Z="$ROOT/z"
FIXTURES="$ROOT/tests/pkg/fixtures"
KEEP=0
for arg in "$@"; do
    case "$arg" in
        --keep) KEEP=1 ;;
        -h|--help)
            sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            echo "tests/pkg_run.sh: unknown argument '$arg' (use --keep)" >&2
            exit 2
            ;;
    esac
done

if [ ! -x "$Z" ]; then
    echo "pkg tests: ERROR: $Z not found/executable" >&2
    exit 2
fi
if [ ! -d "$FIXTURES/mylib" ] || [ ! -d "$FIXTURES/app" ]; then
    echo "pkg tests: ERROR: fixtures missing under $FIXTURES" >&2
    exit 2
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/z-pkg-tests.XXXXXX") || exit 2
cleanup() {
    if [ "$KEEP" -eq 1 ]; then
        echo "pkg tests: kept work dir: $WORK"
    else
        rm -rf "$WORK"
    fi
}
trap cleanup EXIT HUP INT TERM

passed=0
failed=0
ok() {
    passed=$((passed + 1))
    echo "ok   $1"
}
bad() {
    failed=$((failed + 1))
    echo "FAIL $1"
    if [ $# -ge 2 ] && [ -n "$2" ]; then
        printf '%s\n' "$2" | sed 's/^/     /' | tail -6
    fi
}
tail_of() {
    [ -f "$1" ] && tail -6 "$1" || true
}

# ---------------------------------------------------------------------------
# 0. Preflight: `z pkg` must be implemented (otherwise report BLOCKED).
# ---------------------------------------------------------------------------
"$Z" pkg list >"$WORK/preflight.out" 2>&1
if grep -qi "not implemented\|NotImplemented" "$WORK/preflight.out"; then
    echo "pkg tests: BLOCKED (z pkg is not implemented yet; refusing to fake results)"
    tail_of "$WORK/preflight.out"
    exit 2
fi

cp -R "$FIXTURES/mylib" "$WORK/mylib"
cp -R "$FIXTURES/app" "$WORK/app"
APP="$WORK/app"
LIB="$WORK/mylib"

# ---------------------------------------------------------------------------
# 1. add -> list -> verify -> audit -> sbom -> publish --dry-run
# ---------------------------------------------------------------------------
out="$WORK/01_add.out"
(cd "$APP" && "$Z" pkg add ../mylib) >"$out" 2>&1
rc=$?
if [ "$rc" -eq 0 ] && grep -q "mylib" "$APP/z.pkg" && [ -f "$APP/z.lock" ]; then
    ok "add ../mylib (manifest + z.lock written)"
else
    bad "add ../mylib" "rc=$rc
$(tail_of "$out")
manifest: $(grep -n mylib "$APP/z.pkg" 2>/dev/null || echo missing)
lock: $(ls -la "$APP/z.lock" 2>/dev/null || echo missing)"
fi

out="$WORK/02_list.out"
(cd "$APP" && "$Z" pkg list) >"$out" 2>&1
rc=$?
if [ "$rc" -eq 0 ] && grep -q "mylib" "$out"; then
    ok "list (shows mylib)"
else
    bad "list" "rc=$rc
$(tail_of "$out")"
fi

out="$WORK/03_verify_ok.out"
(cd "$APP" && "$Z" pkg verify) >"$out" 2>&1
rc=$?
if [ "$rc" -eq 0 ]; then
    ok "verify (manifest/lock/content consistent)"
else
    bad "verify (expected 0)" "rc=$rc
$(tail_of "$out")"
fi

out="$WORK/04_audit.out"
(cd "$APP" && "$Z" pkg audit) >"$out" 2>&1
rc=$?
if [ "$rc" -eq 0 ] && grep -qi "offline" "$out"; then
    ok "audit (0; offline vulnerability DB notice present)"
else
    bad "audit (expected 0 + offline notice)" "rc=$rc
$(tail_of "$out")"
fi

# M3-27: offline vulnerability DB audit.
printf 'CVE-9999-1\tmylib\t>=0.1.0\thigh\tdemo vulnerability\n' >"$WORK/vuln_hit.tsv"
printf 'CVE-9999-0\tmylib\t>=2.0.0\tlow\tnot applicable\n' >"$WORK/vuln_miss.tsv"
out="$WORK/04b_audit_vuln.out"
(cd "$APP" && "$Z" pkg audit --vuln-db "$WORK/vuln_hit.tsv") >"$out" 2>&1
rc=$?
if [ "$rc" -eq 1 ] && grep -q "vuln: CVE-9999-1 mylib@0.1.0 severity=high" "$out"; then
    ok "audit --vuln-db hit (exit 1 + vuln line)"
else
    bad "audit --vuln-db hit" "rc=$rc
$(tail_of "$out")"
fi

out="$WORK/04c_audit_novuln.out"
(cd "$APP" && "$Z" pkg audit --vuln-db "$WORK/vuln_miss.tsv") >"$out" 2>&1
rc=$?
if [ "$rc" -eq 0 ] && grep -q "0 vulnerability match" "$out"; then
    ok "audit --vuln-db no match (exit 0)"
else
    bad "audit --vuln-db no match" "rc=$rc
$(tail_of "$out")"
fi

out="$WORK/04d_audit_json.out"
(cd "$APP" && "$Z" pkg audit --vuln-db "$WORK/vuln_hit.tsv" --json) >"$out" 2>&1
rc=$?
if [ "$rc" -eq 1 ] && python3 - "$out" >/dev/null 2>&1 <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as f:
    data = json.load(f)
assert data["count"] == 1, data
assert data["vulnerable"][0]["id"] == "CVE-9999-1", data
assert data["vulnerable"][0]["severity"] == "high", data
PY
then
    ok "audit --vuln-db --json (count=1, id/severity)"
else
    bad "audit --vuln-db --json" "rc=$rc
$(tail_of "$out")"
fi

out="$WORK/05_sbom.out"
(cd "$APP" && "$Z" pkg sbom -o sbom.json) >"$out" 2>&1
rc=$?
if [ "$rc" -eq 0 ] && [ -f "$APP/sbom.json" ] &&
    python3 - "$APP/sbom.json" >/dev/null 2>&1 <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as f:
    data = json.load(f)
text = json.dumps(data)
assert isinstance(data, dict), "SBOM root must be a JSON object"
assert "mylib" in text, "SBOM must mention dependency 'mylib'"
assert any(k in data for k in ("components", "packages", "bomFormat")), \
    "SBOM must have components/packages/bomFormat"
PY
then
    ok "sbom -o sbom.json (valid JSON, contains mylib)"
else
    bad "sbom -o sbom.json" "rc=$rc
$(tail_of "$out")"
fi

out="$WORK/06_publish.out"
(cd "$APP" && "$Z" pkg publish --dry-run) >"$out" 2>&1
rc=$?
if [ "$rc" -eq 0 ] && grep -qiE "sha256|hash" "$out"; then
    ok "publish --dry-run (0; content hash printed, offline only)"
else
    bad "publish --dry-run" "rc=$rc
$(tail_of "$out")"
fi

# ---------------------------------------------------------------------------
# 2. Cross-package import: build & run app.
# ---------------------------------------------------------------------------
out="$WORK/07_build.out"
(cd "$APP" && "$Z" build src/main.z -o app_bin) >"$out" 2>&1
rc=$?
if [ "$rc" -eq 0 ] && [ -x "$APP/app_bin" ]; then
    actual=$("$APP/app_bin" 2>&1)
    expected=$(printf '7\n42\n5')
    if [ "$actual" = "$expected" ]; then
        ok "cross-package build+run (mylib.util + mylib.math.add -> 7/42/5)"
    else
        bad "cross-package run output" "expected:
$expected
actual:
$actual"
    fi
else
    bad "cross-package build" "rc=$rc
$(tail_of "$out")"
fi

# ---------------------------------------------------------------------------
# 3. Tamper dependency -> verify fails -> update restores.
# ---------------------------------------------------------------------------
printf '\n// tampered by tests/pkg_run.sh\n' >>"$LIB/src/util.z"
out="$WORK/08_verify_tamper.out"
(cd "$APP" && "$Z" pkg verify) >"$out" 2>&1
rc=$?
if [ "$rc" -ne 0 ]; then
    ok "verify detects tampered dependency (nonzero exit: $rc)"
else
    bad "verify detects tampered dependency (expected nonzero)" "$(tail_of "$out")"
fi

out="$WORK/09_update_restore.out"
(cd "$APP" && "$Z" pkg update) >"$out" 2>&1
rc=$?
out2="$WORK/09b_verify_restore.out"
(cd "$APP" && "$Z" pkg verify) >"$out2" 2>&1
rc2=$?
if [ "$rc" -eq 0 ] && [ "$rc2" -eq 0 ]; then
    ok "update re-locks after content change; verify back to 0"
else
    bad "update/verify restore" "update rc=$rc verify rc=$rc2
$(tail_of "$out")
$(tail_of "$out2")"
fi

# ---------------------------------------------------------------------------
# 4. Negative: registry-only command without --registry is a usage error (exit 2).
# ---------------------------------------------------------------------------
out="$WORK/10_yank.out"
(cd "$APP" && "$Z" pkg yank mylib) >"$out" 2>&1
rc=$?
if [ "$rc" -eq 2 ] && grep -qiE "offline|requires .*--registry|usage" "$out"; then
    ok "yank -> exit 2 (needs --registry; offline/usage notice)"
else
    bad "yank (expected exit 2 + registry/usage notice)" "rc=$rc
$(tail_of "$out")"
fi

# ---------------------------------------------------------------------------
# 5. Negative: add a nonexistent path -> clear error.
# ---------------------------------------------------------------------------
out="$WORK/11_add_missing.out"
(cd "$APP" && "$Z" pkg add ../nonexistent-mylib) >"$out" 2>&1
rc=$?
if [ "$rc" -eq 1 ] || [ "$rc" -eq 2 ]; then
    if grep -qiE "not found|no such|does not exist|missing|cannot|不存在|路径|path" "$out"; then
        ok "add ../nonexistent -> exit $rc with clear error"
    else
        bad "add ../nonexistent (error text unclear)" "rc=$rc
$(tail_of "$out")"
    fi
else
    bad "add ../nonexistent (expected exit 1/2)" "rc=$rc
$(tail_of "$out")"
fi

# ---------------------------------------------------------------------------
# 6. Negative: version constraint mismatch (mylib 1.0.0 vs ^0.1.0).
# ---------------------------------------------------------------------------
cp "$LIB/z.pkg" "$WORK/mylib.z.pkg.orig"
sed 's/^version = "0.1.0"$/version = "1.0.0"/' "$LIB/z.pkg" >"$WORK/mylib.z.pkg.new"
mv "$WORK/mylib.z.pkg.new" "$LIB/z.pkg"
out="$WORK/12_version_mismatch.out"
(cd "$APP" && "$Z" pkg update) >"$out" 2>&1
rc=$?
if [ "$rc" -ne 0 ]; then
    if grep -qiE "version|constraint|0\.1\.0|1\.0\.0" "$out"; then
        ok "version constraint mismatch (mylib 1.0.0 vs ^0.1.0) rejected (exit $rc)"
    else
        bad "version constraint mismatch (error text unclear)" "rc=$rc
$(tail_of "$out")"
    fi
else
    bad "version constraint mismatch (expected nonzero exit)" "$(tail_of "$out")"
fi
cp "$WORK/mylib.z.pkg.orig" "$LIB/z.pkg"

# ---------------------------------------------------------------------------
# 7. Negative: manifest syntax error.
# ---------------------------------------------------------------------------
cp "$APP/z.pkg" "$WORK/app.z.pkg.bak"
printf '[package\n' >>"$APP/z.pkg"
out="$WORK/13_manifest_bad.out"
(cd "$APP" && "$Z" pkg verify) >"$out" 2>&1
rc=$?
if [ "$rc" -ne 0 ] && grep -qiE "malformed|syntax|parse|toml|header|invalid" "$out"; then
    ok "manifest syntax error rejected (verify exit $rc)"
else
    bad "manifest syntax error (expected nonzero + parse error text)" "rc=$rc
$(tail_of "$out")"
fi
cp "$WORK/app.z.pkg.bak" "$APP/z.pkg"

# ---------------------------------------------------------------------------
# 8. Final consistency: restore lock and verify pass again.
# ---------------------------------------------------------------------------
out="$WORK/14_update_final.out"
(cd "$APP" && "$Z" pkg update) >"$out" 2>&1
rc=$?
out2="$WORK/14b_verify_final.out"
(cd "$APP" && "$Z" pkg verify) >"$out2" 2>&1
rc2=$?
if [ "$rc" -eq 0 ] && [ "$rc2" -eq 0 ]; then
    ok "final update+verify after negatives (0)"
else
    bad "final update+verify" "update rc=$rc verify rc=$rc2
$(tail_of "$out")
$(tail_of "$out2")"
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
echo
echo "pkg tests: $passed passed, $failed failed"
if [ "$failed" -ne 0 ]; then
    exit 1
fi
exit 0
