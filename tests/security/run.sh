#!/bin/sh
# M3-24 §18 安全 e2e：模板 HTML 转义 + CSRF 校验（403/200），3 次稳定。

set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2
export PATH="$ROOT/.toolchain/bin:$PATH"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/z-security-e2e.XXXXXX") || exit 2
SRV_PID=""
cleanup() {
    if [ -n "$SRV_PID" ]; then
        kill -TERM "$SRV_PID" 2>/dev/null || true
        wait "$SRV_PID" 2>/dev/null || true
    fi
    rm -rf "$TMP"
}
trap cleanup EXIT HUP INT TERM

echo "== Z security e2e (M3-24) =="

if ! ./z build tests/security/server_main.z -o "$TMP/server" >"$TMP/build.log" 2>&1; then
    echo "security tests: BLOCKED (server build failed)"
    tail -15 "$TMP/build.log"
    exit 2
fi

"$TMP/server" >"$TMP/server.out" 2>"$TMP/server.err" &
SRV_PID=$!
PORT=""
i=0
while [ "$i" -lt 200 ]; do
    if grep -q '^PORT=' "$TMP/server.out" 2>/dev/null; then
        PORT=$(sed -n 's/^PORT=//p' "$TMP/server.out" | head -1)
        break
    fi
    i=$((i + 1)); sleep 0.05
done
if [ -z "$PORT" ]; then
    echo "security tests: BLOCKED (server did not print PORT=)"
    tail -10 "$TMP/server.err"
    exit 2
fi
echo "server port: $PORT"

pass=0; fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; shift; for l in "$@"; do echo "     $l"; done; }

prev=""; stable=1
for run in 1 2 3; do
    out="$TMP/py.$run.out"
    if python3 tests/security/client.py "$PORT" >"$out" 2>"$TMP/py.$run.err"; then
        [ "$run" -eq 1 ] && ok "python client (escape/CSRF 403/200)"
    else
        bad "python client #$run" "$(tail -15 "$out")" "$(tail -5 "$TMP/py.$run.err")"
        continue
    fi
    if [ -n "$prev" ] && ! cmp -s "$prev" "$out"; then stable=0; fi
    prev="$out"
done
[ "$stable" -eq 1 ] && ok "3x python client output identical" || bad "3x python client output stable"

c="$TMP/py.1.out"
for pat in html_escaped_ok js_context_ok attr_context_ok auto_text_attr_ok auto_js_ok csrf_token_present csrf_valid_200 csrf_invalid_403 csrf_missing_403 security_client_ok; do
    if grep -qx -- "$pat" "$c" 2>/dev/null; then
        ok "$pat"
    else
        bad "$pat" "missing in python output:" "$(head -15 "$c" 2>/dev/null)"
    fi
done

if [ -n "$SRV_PID" ]; then
    kill -TERM "$SRV_PID" 2>/dev/null || true
    wait "$SRV_PID" 2>/dev/null
    SRV_PID=""
fi

echo
echo "security tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
exit 0
