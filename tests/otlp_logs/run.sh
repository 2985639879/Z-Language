#!/bin/sh
# M3-7 OTLP /v1/logs + 日志文件 sink e2e。
#
#   bash tests/otlp_logs/run.sh
#
# python stub 两个监听：OK（/v1/logs → 200，捕获 JSON body）/ BAD（→ 404）。
# 运行 tests/otlp_logs/server_main.z 3 次：导出日志（ok 端口 200、bad 端口真实 404）、
# 文件 sink 写一条；断言 stdout 3 次一致、捕获 JSON 结构/字段、日志文件含 sink 行。
# 构建/运行时未就绪 → BLOCKED（exit 2）。

set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2
export PATH="$ROOT/.toolchain/bin:$PATH"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/z-otlp-logs-e2e.XXXXXX") || exit 2
STUB_PID=""
cleanup() {
    if [ -n "$STUB_PID" ]; then
        kill -TERM "$STUB_PID" 2>/dev/null || true
        wait "$STUB_PID" 2>/dev/null || true
    fi
    rm -rf "$TMP"
}
trap cleanup EXIT HUP INT TERM

echo "== Z OTLP logs e2e (M3-7) =="

if ! ./z build tests/otlp_logs/server_main.z -o "$TMP/server" >"$TMP/build.log" 2>&1; then
    echo "otlp_logs tests: BLOCKED (server build failed)"
    tail -15 "$TMP/build.log"
    exit 2
fi

CAPTURE="$TMP/capture.jsonl"
LOGFILE="$TMP/app.log"
python3 tests/otlp_logs/stub_server.py "$CAPTURE" >"$TMP/stub.out" 2>"$TMP/stub.err" &
STUB_PID=$!
i=0
OK_PORT=""; BAD_PORT=""
while [ "$i" -lt 200 ]; do
    line=$(sed -n '1p' "$TMP/stub.out" 2>/dev/null)
    if [ -n "$line" ]; then
        OK_PORT=$(printf '%s\n' "$line" | sed -n 's/.*OK_PORT=\([0-9]*\).*/\1/p')
        BAD_PORT=$(printf '%s\n' "$line" | sed -n 's/.*BAD_PORT=\([0-9]*\).*/\1/p')
        [ -n "$OK_PORT" ] && [ -n "$BAD_PORT" ] && break
    fi
    i=$((i + 1)); sleep 0.05
done
if [ -z "$OK_PORT" ] || [ -z "$BAD_PORT" ]; then
    echo "otlp_logs tests: BLOCKED (stub did not print ports)"
    tail -10 "$TMP/stub.err"
    exit 2
fi
echo "stub ports: ok=$OK_PORT bad=$BAD_PORT"

pass=0; fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; shift; for l in "$@"; do echo "     $l"; done; }

prev=""; stable=1
for run in 1 2 3; do
    out="$TMP/run.$run.out"
    if "$TMP/server" "$OK_PORT" "$BAD_PORT" "$LOGFILE" >"$out" 2>"$TMP/run.$run.err"; then
        [ "$run" -eq 1 ] && ok "server run (export 200 / 404 / file sink)"
    else
        bad "server run #$run" "$(tail -15 "$out")" "$(tail -5 "$TMP/run.$run.err")"
        continue
    fi
    if [ -n "$prev" ] && ! cmp -s "$prev" "$out"; then stable=0; fi
    prev="$out"
done
[ "$stable" -eq 1 ] && ok "3x server output identical" || bad "3x server output stable"

c="$TMP/run.1.out"
for pat in "export_status=200" "export_ok=true" "export404_status=404" "export404_ok=false" "file_written=1" "otlp_e2e_ok"; do
    if grep -qx -- "$pat" "$c" 2>/dev/null; then
        ok "$pat"
    else
        bad "$pat" "missing in server output:" "$(head -15 "$c" 2>/dev/null)"
    fi
done

if python3 tests/otlp_logs/verify.py "$CAPTURE" >"$TMP/verify.out" 2>&1; then
    ok "$(tail -1 "$TMP/verify.out")"
else
    bad "OTLP JSON verify" "$(tail -20 "$TMP/verify.out")"
fi

if grep -q "file-sink-test" "$LOGFILE" 2>/dev/null && grep -q "level=info" "$LOGFILE" 2>/dev/null; then
    ok "log file sink wrote logfmt line"
else
    bad "log file sink content" "$(head -5 "$LOGFILE" 2>/dev/null)"
fi

if [ -n "$STUB_PID" ]; then
    kill -TERM "$STUB_PID" 2>/dev/null || true
    wait "$STUB_PID" 2>/dev/null
    STUB_PID=""
fi

echo
echo "otlp_logs tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
exit 0
