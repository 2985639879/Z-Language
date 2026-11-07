#!/bin/sh
# M2-24 WebSocket e2e（RFC 6455 最小子集 / 规范 §15.2）。
#
#   bash tests/ws/run.sh
#
# 启动 tests/ws/server_main.z（port 0）→ python raw-socket 客户端（tests/ws/client.py）
# 做握手/文本 echo/二进制 echo/ping→pong/close 1000/超长帧拒绝；每个客户端 3 次运行
# 输出必须一致；最后 SIGTERM 验证服务端优雅退出。
#
# runtime `zrt_ws_*` 未就绪时构建失败 → BLOCKED（exit 2，不伪造）。

set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2
export PATH="$ROOT/.toolchain/bin:$PATH"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/z-ws-e2e.XXXXXX") || exit 2
SRV_PID=""
cleanup() {
    if [ -n "$SRV_PID" ]; then
        kill -TERM "$SRV_PID" 2>/dev/null || true
        wait "$SRV_PID" 2>/dev/null || true
    fi
    rm -rf "$TMP"
}
trap cleanup EXIT HUP INT TERM

echo "== Z WebSocket e2e (M2-24) =="

if ! ./z build tests/ws/server_main.z -o "$TMP/server" >"$TMP/build.log" 2>&1; then
    if grep -qE "zrt_ws_|undefined symbol|undefined reference" "$TMP/build.log"; then
        echo "ws tests: BLOCKED (runtime zrt_ws_* not implemented yet)"
    else
        echo "ws tests: BLOCKED (server build failed)"
    fi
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
    echo "ws tests: BLOCKED (server did not print PORT=)"
    tail -10 "$TMP/server.err"
    exit 2
fi
echo "server port: $PORT"

pass=0; fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; shift; for l in "$@"; do echo "     $l"; done; }

prev=""
stable=1
for run in 1 2 3; do
    out="$TMP/client.$run.out"
    if python3 tests/ws/client.py "$PORT" >"$out" 2>"$TMP/client.$run.err"; then
        if [ "$run" -eq 1 ]; then ok "client (handshake/text/binary/ping/close/oversized)"; fi
    else
        bad "client run #$run" "$(tail -15 "$out")"
        continue
    fi
    if [ -n "$prev" ] && ! cmp -s "$prev" "$out"; then stable=0; fi
    prev="$out"
done
[ "$stable" -eq 1 ] && ok "3x client output identical" || bad "3x client output stable"

c="$TMP/client.1.out"
for pat in "handshake=101" "accept_header=ok" "explicit_headers=ok" "explicit_echo=ok" "text_echo=ok" "binary_echo=ok" "ping_pong=ok" "close_1000=ok" "oversized_rejected=ok" "ws_client_ok"; do
    if grep -qF -- "$pat" "$c" 2>/dev/null; then
        ok "$pat"
    else
        bad "$pat" "missing in client output:" "$(head -20 "$c" 2>/dev/null)"
    fi
done

if [ -n "$SRV_PID" ]; then
    kill -TERM "$SRV_PID" 2>/dev/null || true
    wait "$SRV_PID" 2>/dev/null
    srv_rc=$?
    SRV_PID=""
    if [ "$srv_rc" -eq 0 ]; then ok "server SIGTERM exit 0"; else bad "server SIGTERM" "rc=$srv_rc"; fi
fi

echo
echo "ws tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
exit 0
