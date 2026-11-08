#!/bin/sh
# M3-3 std.frontend e2e（§11.2 静态资源/SPA/转义）。
#
#   bash tests/frontend/run.sh
#
# 构建 tests/frontend/server_main.z（临时资源根 + 根外 secret.txt），启动 port 0，
# python client 覆盖：HTML 200+安全头/覆盖头、CSS/JS Content-Type/Cache-Control、
# 缺失 404、原始/URL 编码/绝对路径遍历拒绝、SPA Accept fallback、html_escape。
# 客户端 3 次输出逐字节一致；最后 SIGTERM。构建/运行时未就绪 → BLOCKED（exit 2）。

set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2
export PATH="$ROOT/.toolchain/bin:$PATH"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/z-frontend-e2e.XXXXXX") || exit 2
SRV_PID=""
cleanup() {
    if [ -n "$SRV_PID" ]; then
        kill -TERM "$SRV_PID" 2>/dev/null || true
        wait "$SRV_PID" 2>/dev/null || true
    fi
    rm -rf "$TMP"
}
trap cleanup EXIT HUP INT TERM

echo "== Z frontend e2e (M3-3) =="

if ! ./z build tests/frontend/server_main.z -o "$TMP/server" >"$TMP/build.log" 2>&1; then
    echo "frontend tests: BLOCKED (server build failed)"
    tail -15 "$TMP/build.log"
    exit 2
fi

mkdir -p "$TMP/root"
cp -R tests/frontend/assets/. "$TMP/root/" || exit 2
cp tests/frontend/secret.txt "$TMP/secret.txt" || exit 2

"$TMP/server" "$TMP/root" >"$TMP/server.out" 2>"$TMP/server.err" &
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
    echo "frontend tests: BLOCKED (server did not print PORT=)"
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
    if python3 tests/frontend/client.py "$PORT" >"$out" 2>"$TMP/client.$run.err"; then
        [ "$run" -eq 1 ] && ok "client (html/static/404/traversal/spa/escape)"
    else
        bad "client run #$run" "$(tail -20 "$out")" "$(tail -5 "$TMP/client.$run.err")"
        continue
    fi
    if [ -n "$prev" ] && ! cmp -s "$prev" "$out"; then stable=0; fi
    prev="$out"
done
[ "$stable" -eq 1 ] && ok "3x client output identical" || bad "3x client output stable"

c="$TMP/client.1.out"
for pat in html_ok security_headers_ok override_ok css_ok cache_length_ok js_ok missing_404 traversal_denied traversal_encoded_denied traversal_absolute_denied spa_fallback_ok spa_json_404 escape_ok frontend_client_ok; do
    if grep -qx -- "$pat" "$c" 2>/dev/null; then
        ok "$pat"
    else
        bad "$pat" "missing in client output:" "$(head -25 "$c" 2>/dev/null)"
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
echo "frontend tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
exit 0
