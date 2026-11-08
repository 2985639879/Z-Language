#!/bin/sh
# M3-17 HTTP gzip e2e：python 压缩请求→服务端解码回显 / 坏编码 400 / 超限 413 /
# 无编码不变；Z 客户端 http_get_gzip 解码 gzip 响应与普通响应；3 次稳定。

set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2
export PATH="$ROOT/.toolchain/bin:$PATH"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/z-http-gzip-e2e.XXXXXX") || exit 2
SRV_PID=""
cleanup() {
    if [ -n "$SRV_PID" ]; then
        kill -TERM "$SRV_PID" 2>/dev/null || true
        wait "$SRV_PID" 2>/dev/null || true
    fi
    rm -rf "$TMP"
}
trap cleanup EXIT HUP INT TERM

echo "== Z HTTP gzip e2e (M3-17) =="

if ! ./z build tests/http_gzip/server_main.z -o "$TMP/server" >"$TMP/build_server.log" 2>&1; then
    echo "http_gzip tests: BLOCKED (server build failed)"
    tail -15 "$TMP/build_server.log"
    exit 2
fi
if ! ./z build tests/http_gzip/client_main.z -o "$TMP/client" >"$TMP/build_client.log" 2>&1; then
    echo "http_gzip tests: BLOCKED (client build failed)"
    tail -15 "$TMP/build_client.log"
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
    echo "http_gzip tests: BLOCKED (server did not print PORT=)"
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
    if python3 tests/http_gzip/client.py "$PORT" >"$out" 2>"$TMP/py.$run.err"; then
        [ "$run" -eq 1 ] && ok "python client (gzip/bad/bomb/plain)"
    else
        bad "python client #$run" "$(tail -15 "$out")" "$(tail -5 "$TMP/py.$run.err")"
        continue
    fi
    if [ -n "$prev" ] && ! cmp -s "$prev" "$out"; then stable=0; fi
    prev="$out"
done
[ "$stable" -eq 1 ] && ok "3x python client output identical" || bad "3x python client output stable"

c="$TMP/py.1.out"
for pat in request_gzip_ok bad_encoding_400 bomb_413 no_encoding_ok http_gzip_client_ok; do
    if grep -qx -- "$pat" "$c" 2>/dev/null; then
        ok "$pat"
    else
        bad "$pat" "missing in python output:" "$(head -15 "$c" 2>/dev/null)"
    fi
done

prev=""; stable=1
for run in 1 2 3; do
    out="$TMP/z.$run.out"
    if "$TMP/client" 127.0.0.1 "$PORT" >"$out" 2>"$TMP/z.$run.err"; then
        [ "$run" -eq 1 ] && ok "Z client (gzip resp/plain/404)"
    else
        bad "Z client #$run" "$(tail -15 "$out")" "$(tail -5 "$TMP/z.$run.err")"
        continue
    fi
    if [ -n "$prev" ] && ! cmp -s "$prev" "$out"; then stable=0; fi
    prev="$out"
done
[ "$stable" -eq 1 ] && ok "3x Z client output identical" || bad "3x Z client output stable"

zc="$TMP/z.1.out"
for pat in "gzip_len=21" "gzip_body_ok=true" "plain_len=14" "plain_body_ok=true" "missing_status_ok=true" "http_gzip_zclient_ok"; do
    if grep -qx -- "$pat" "$zc" 2>/dev/null; then
        ok "$pat"
    else
        bad "$pat" "missing in Z client output:" "$(head -15 "$zc" 2>/dev/null)"
    fi
done

if [ -n "$SRV_PID" ]; then
    kill -TERM "$SRV_PID" 2>/dev/null || true
    wait "$SRV_PID" 2>/dev/null
    SRV_PID=""
fi

echo
echo "http_gzip tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
exit 0
