#!/bin/sh
# M2-26 OTLP trace e2e（OTLP/HTTP JSON /v1/traces）。
#
#   bash tests/otlp/run.sh
#
# python stub 接收 POST /v1/traces 并校验 JSON（traceId 32hex/spanId 16hex/name/
# 时间/status/request_id/路径），返回 200；真实 Z HTTP server 未实现该路径 → 404。
# 客户端运行 3 次，输出必须逐字节一致；stub 校验必须全部通过。

set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2
export PATH="$ROOT/.toolchain/bin:$PATH"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/z-otlp-e2e.XXXXXX") || exit 2
SRV_PID=""
STUB_PID=""
cleanup() {
    if [ -n "$SRV_PID" ]; then kill -TERM "$SRV_PID" 2>/dev/null || true; wait "$SRV_PID" 2>/dev/null || true; fi
    if [ -n "$STUB_PID" ]; then kill -TERM "$STUB_PID" 2>/dev/null || true; wait "$STUB_PID" 2>/dev/null || true; fi
    rm -rf "$TMP"
}
trap cleanup EXIT HUP INT TERM

echo "== Z OTLP trace e2e (M2-26) =="

if ! ./z build tests/otlp/client_main.z -o "$TMP/client" >"$TMP/build_client.log" 2>&1; then
    echo "otlp tests: BLOCKED (client build failed)"
    tail -15 "$TMP/build_client.log"
    exit 2
fi
if ! ./z build tests/http/server_main.z -o "$TMP/server" >"$TMP/build_server.log" 2>&1; then
    echo "otlp tests: BLOCKED (server build failed)"
    tail -15 "$TMP/build_server.log"
    exit 2
fi

python3 tests/otlp/stub.py >"$TMP/stub.out" 2>"$TMP/stub.err" &
STUB_PID=$!
STUB_PORT=""
i=0
while [ "$i" -lt 200 ]; do
    if grep -q '^PORT=' "$TMP/stub.out" 2>/dev/null; then
        STUB_PORT=$(sed -n 's/^PORT=//p' "$TMP/stub.out" | head -1)
        break
    fi
    i=$((i + 1)); sleep 0.05
done
if [ -z "$STUB_PORT" ]; then
    echo "otlp tests: BLOCKED (stub did not print PORT=)"
    tail -10 "$TMP/stub.err"
    exit 2
fi
echo "stub port: $STUB_PORT"

"$TMP/server" >"$TMP/server.out" 2>"$TMP/server.err" &
SRV_PID=$!
REAL_PORT=""
i=0
while [ "$i" -lt 200 ]; do
    if grep -q '^PORT=' "$TMP/server.out" 2>/dev/null; then
        REAL_PORT=$(sed -n 's/^PORT=//p' "$TMP/server.out" | head -1)
        break
    fi
    i=$((i + 1)); sleep 0.05
done
if [ -z "$REAL_PORT" ]; then
    echo "otlp tests: BLOCKED (server did not print PORT=)"
    tail -10 "$TMP/server.err"
    exit 2
fi
echo "server port: $REAL_PORT"

pass=0; fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; shift; for l in "$@"; do echo "     $l"; done; }

prev=""
stable=1
for run in 1 2 3; do
    if ! "$TMP/client" "$STUB_PORT" "$REAL_PORT" >"$TMP/out.$run" 2>"$TMP/err.$run"; then
        bad "client run #$run" "$(tail -8 "$TMP/err.$run")"
        continue
    fi
    if [ -n "$prev" ] && ! cmp -s "$prev" "$TMP/out.$run"; then stable=0; fi
    prev="$TMP/out.$run"
done
[ "$stable" -eq 1 ] && ok "3x client output identical" || bad "3x client output stable"

c="$TMP/out.1"
need() {
    if grep -qF -- "$3" "$1" 2>/dev/null; then ok "$2"; else bad "$2" "missing '$3' in $(basename "$1")"; fi
}
need "$c" "trace_count=2" "trace_count=2"
need "$c" "trace_dropped=0" "trace_dropped=0"
need "$c" "json_len_positive" "json_len_positive=true"
need "$c" "json has traceId" "json_has_trace_id=true"
need "$c" "json has resourceSpans" "json_has_resource_spans=true"
need "$c" "stub status 200" "otlp_stub_status=200"
need "$c" "stub export ok" "otlp_stub_ok=true"
need "$c" "real server 404" "otlp_real_status=404"
need "$c" "real server not ok" "otlp_real_ok=false"
need "$c" "metrics JSON labels" "metrics_labels_json=true"
need "$c" "metrics multi labels JSON" "metrics_labels_multi=true"
need "$c" "metrics exemplars" "metrics_exemplars=true"
need "$c" "metrics no exemplars compat" "metrics_no_exemplars=true"
need "$c" "metrics export status" "otlp_metrics_status=200"
need "$c" "metrics export ok" "otlp_metrics_ok=true"
need "$c" "sampling 0% count" "sampling_0_count=0"
need "$c" "sampling 0% dropped" "sampling_0_dropped=1"
need "$c" "sampling 0% empty spans" "sampling_0_empty=true"
need "$c" "sampling 100% has span" "sampling_1_has_span=true"
need "$c" "client final marker" "otlp_main_ok"

if grep -q 'stub_ok=true' "$TMP/stub.out"; then
    ok "python stub validated JSON (path/ids/name/time/status/request_id)"
else
    bad "python stub JSON validation" "$(tail -20 "$TMP/stub.out")"
fi
if grep -q 'stub_metrics_ok=true' "$TMP/stub.out"; then
    ok "python stub validated /v1/metrics labels attributes"
else
    bad "python stub /v1/metrics validation" "$(grep 'stub_metrics' "$TMP/stub.out" | tail -10)"
fi
if grep -q 'stub_metrics_ok=false' "$TMP/stub.out"; then
    bad "python stub /v1/metrics invalid" "$(grep 'stub_metrics_error=' "$TMP/stub.out" | head -5)"
fi
if grep -q 'stub_ok=false' "$TMP/stub.out"; then
    bad "python stub reported invalid JSON" "$(grep 'stub_error=' "$TMP/stub.out" | head -5)"
fi

if [ -n "$SRV_PID" ]; then
    kill -TERM "$SRV_PID" 2>/dev/null || true
    wait "$SRV_PID" 2>/dev/null
    srv_rc=$?
    SRV_PID=""
    if [ "$srv_rc" -eq 0 ]; then ok "server SIGTERM exit 0"; else bad "server SIGTERM" "rc=$srv_rc"; fi
fi

echo
echo "otlp trace tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
exit 0
