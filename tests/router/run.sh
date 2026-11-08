#!/bin/sh
# M3-8 哈希 + 分段路由器 e2e（§10.5.3）。
#
#   bash tests/router/run.sh
#
# server_main.z：50 静态路由 + GET /users/:id + GET /files/:name/meta + 中间件短路；
# python client 断言 50 路由逐条命中、参数、中间件头/短路 403、405、404；3 次一致。

set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2
export PATH="$ROOT/.toolchain/bin:$PATH"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/z-router-e2e.XXXXXX") || exit 2
SRV_PID=""
cleanup() {
    if [ -n "$SRV_PID" ]; then
        kill -TERM "$SRV_PID" 2>/dev/null || true
        wait "$SRV_PID" 2>/dev/null || true
    fi
    rm -rf "$TMP"
}
trap cleanup EXIT HUP INT TERM

echo "== Z router e2e (M3-8) =="

if ! ./z build tests/router/server_main.z -o "$TMP/server" >"$TMP/build.log" 2>&1; then
    echo "router tests: BLOCKED (server build failed)"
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
    echo "router tests: BLOCKED (server did not print PORT=)"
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
    if python3 tests/router/client.py "$PORT" >"$out" 2>"$TMP/client.$run.err"; then
        [ "$run" -eq 1 ] && ok "client (50 routes/params/middleware/404/405)"
    else
        bad "client run #$run" "$(tail -20 "$out")" "$(tail -5 "$TMP/client.$run.err")"
        continue
    fi
    if [ -n "$prev" ] && ! cmp -s "$prev" "$out"; then stable=0; fi
    prev="$out"
done
[ "$stable" -eq 1 ] && ok "3x client output identical" || bad "3x client output stable"

c="$TMP/client.1.out"
for pat in route_50_ok param_ok middleware_ok m405_404_ok router_client_ok; do
    if grep -qx -- "$pat" "$c" 2>/dev/null; then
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
    if [ "$srv_rc" -eq 0 ] || [ "$srv_rc" -eq 143 ]; then
        ok "server SIGTERM stopped (rc=$srv_rc)"
    else
        bad "server SIGTERM" "rc=$srv_rc"
    fi
fi

echo
echo "router tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
exit 0
