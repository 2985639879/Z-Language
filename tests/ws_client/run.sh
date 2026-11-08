#!/bin/sh
# M3-16 WebSocket 客户端 e2e：python echo 服务端 + Z 客户端。
#
#   bash tests/ws_client/run.sh
#
# python 最小 RFC6455 echo 服务端（握手/掩码帧解码/text+binary echo/ping→pong/close），
# Z 客户端 ws_connect → hello → binary → ping → close；连续 3 次输出一致。
# 构建/运行不可用 → BLOCKED（exit 2）。

set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2
export PATH="$ROOT/.toolchain/bin:$PATH"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/z-ws-client-e2e.XXXXXX") || exit 2
SRV_PID=""
cleanup() {
    if [ -n "$SRV_PID" ]; then
        kill -TERM "$SRV_PID" 2>/dev/null || true
        wait "$SRV_PID" 2>/dev/null || true
    fi
    rm -rf "$TMP"
}
trap cleanup EXIT HUP INT TERM

echo "== Z WebSocket client e2e (M3-16) =="

if ! ./z build tests/ws_client/client_main.z -o "$TMP/client" >"$TMP/build.log" 2>&1; then
    echo "ws_client tests: BLOCKED (client build failed)"
    tail -15 "$TMP/build.log"
    exit 2
fi

python3 tests/ws_client/server.py >"$TMP/server.out" 2>"$TMP/server.err" &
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
    echo "ws_client tests: BLOCKED (server did not print PORT=)"
    tail -10 "$TMP/server.err"
    exit 2
fi
echo "server port: $PORT"

pass=0; fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; shift; for l in "$@"; do echo "     $l"; done; }

prev=""; stable=1
for run in 1 2 3; do
    out="$TMP/client.$run.out"
    if "$TMP/client" 127.0.0.1 "$PORT" /ws >"$out" 2>"$TMP/client.$run.err"; then
        [ "$run" -eq 1 ] && ok "client (handshake/text/binary/ping/close)"
    else
        bad "client run #$run" "$(tail -15 "$out")" "$(tail -5 "$TMP/client.$run.err")"
        continue
    fi
    if [ -n "$prev" ] && ! cmp -s "$prev" "$out"; then stable=0; fi
    prev="$out"
done
[ "$stable" -eq 1 ] && ok "3x client output identical" || bad "3x client output stable"

c="$TMP/client.1.out"
for pat in "connected=1" "text_echo=hello" "binary_echo_ok=true" "ping_ok=true" "close_ok=true" "ws_client_ok"; do
    if grep -qx -- "$pat" "$c" 2>/dev/null; then
        ok "$pat"
    else
        bad "$pat" "missing in client output:" "$(head -15 "$c" 2>/dev/null)"
    fi
done

if [ -n "$SRV_PID" ]; then
    kill -TERM "$SRV_PID" 2>/dev/null || true
    wait "$SRV_PID" 2>/dev/null
    SRV_PID=""
fi

echo
echo "ws_client tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
exit 0
