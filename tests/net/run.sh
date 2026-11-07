#!/bin/sh
# M2-21 e2e：TCP/HTTP 客户端 + OTLP 导出（loopback）。
#
#   bash tests/net/run.sh
#
# 启动 tests/http/server_main.z（port 0），解析 PORT=<n>；
# 用 tests/net/client_main.z 做 GET /（断言 200 + body）与 POST /echo（回显断言），
# 并验证未知路径 /metrics 得到 404；OTLP 假端口（9）走明确错误路径；
# tests/net/otlp_main.z 验证 OTLP JSON 构造片段、真实 server 404 状态判定与假端口错误；
# 每个程序运行 3 次，输出必须逐字节一致。
#
# runtime 未提供 zrt_net_* 时构建失败 → BLOCKED（exit 2），不伪造结果。

set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2
export PATH="$ROOT/.toolchain/bin:$PATH"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/z-net-e2e.XXXXXX") || exit 2
SRV_PID=""
cleanup() {
    if [ -n "$SRV_PID" ]; then
        kill -TERM "$SRV_PID" 2>/dev/null || true
        wait "$SRV_PID" 2>/dev/null || true
    fi
    rm -rf "$TMP"
}
trap cleanup EXIT HUP INT TERM

echo "== Z net client e2e (M2-21) =="

if ! ./z build tests/http/server_main.z -o "$TMP/server" >"$TMP/build_server.log" 2>&1; then
    echo "net tests: BLOCKED (server build failed)"
    tail -15 "$TMP/build_server.log"
    exit 2
fi
if ! ./z build tests/net/client_main.z -o "$TMP/client" >"$TMP/build_client.log" 2>&1; then
    echo "net tests: BLOCKED (client build failed — zrt_net_* 未就绪?)"
    tail -15 "$TMP/build_client.log"
    exit 2
fi
if ! ./z build tests/net/otlp_main.z -o "$TMP/otlp" >"$TMP/build_otlp.log" 2>&1; then
    echo "net tests: BLOCKED (otlp build failed)"
    tail -15 "$TMP/build_otlp.log"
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
    i=$((i + 1))
    sleep 0.05
done
if [ -z "$PORT" ]; then
    echo "net tests: BLOCKED (server did not print PORT=)"
    cat "$TMP/server.err" | tail -10
    exit 2
fi
echo "server port: $PORT"

pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }

stable=1
prev=""
prev_otlp=""
for run in 1 2 3; do
    if ! "$TMP/client" "$PORT" >"$TMP/out.$run" 2>"$TMP/err.$run"; then
        bad "client run #$run" "$(tail -5 "$TMP/err.$run")"
        continue
    fi
    if ! "$TMP/otlp" "$PORT" >"$TMP/otlp.$run" 2>"$TMP/oerr.$run"; then
        bad "otlp run #$run" "$(tail -5 "$TMP/oerr.$run")"
        continue
    fi
    if [ -n "$prev" ]; then
        cmp -s "$prev" "$TMP/out.$run" || stable=0
        cmp -s "$prev_otlp" "$TMP/otlp.$run" || stable=0
    fi
    prev="$TMP/out.$run"
    prev_otlp="$TMP/otlp.$run"
done
[ "$stable" -eq 1 ] && ok "3x runs produce identical output" || bad "3x runs stable"

need() {
    file=$1
    name=$2
    pat=$3
    if grep -qF -- "$pat" "$file" 2>/dev/null; then
        ok "$name"
    else
        bad "$name" "missing '$pat' in $(basename "$file"):
$(cat "$file" 2>/dev/null | head -20)"
    fi
}
out="$TMP/out.1"
need "$out" "GET / status 200" "get_status=200"
need "$out" "GET / body" "get_body_has_hello=true"
need "$out" "POST /echo status 200" "post_status=200"
need "$out" "POST /echo body" "post_echo_ok=true"
need "$out" "unknown path 404" "metrics_status=404"
need "$out" "OTLP fake port -> clear error" "otlp_fake=err"
need "$out" "client final marker" "client_ok"

o="$TMP/otlp.1"
need "$o" "otlp_export_ok(200)" "otlp_ok_200=true"
need "$o" "otlp_export_ok(404) false" "otlp_ok_404=false"
need "$o" "OTLP JSON length" "json_len_positive=true"
need "$o" "OTLP JSON service.name" "json_has_service=true"
need "$o" "OTLP JSON counter sum" "json_has_counter=true"
need "$o" "OTLP JSON histogram" "json_has_histogram=true"
need "$o" "OTLP real 404 status" "otlp_real_status=404"
need "$o" "OTLP real not ok" "otlp_real_ok=false"
need "$o" "OTLP fake network error" "otlp_fake_error=true"
need "$o" "otlp final marker" "otlp_main_ok"

if [ -n "$SRV_PID" ]; then
    kill -TERM "$SRV_PID" 2>/dev/null || true
    wait "$SRV_PID" 2>/dev/null
    srv_rc=$?
    SRV_PID=""
    if [ "$srv_rc" -eq 0 ]; then
        ok "server graceful SIGTERM exit 0"
    else
        bad "server SIGTERM exit code" "rc=$srv_rc"
    fi
fi

echo
echo "net tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
exit 0
