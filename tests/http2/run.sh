#!/bin/sh
# M3-29 HTTP/2 h2c e2e：python raw 客户端 → Z 服务端（多流乱序 GET/POST/404）；
# Z 客户端 → python raw h2c 服务端；3 次稳定。

set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2
export PATH="$ROOT/.toolchain/bin:$PATH"
PYTHONPATH="$ROOT/tests/http2${PYTHONPATH:+:$PYTHONPATH}"
export PYTHONPATH

TMP=$(mktemp -d "${TMPDIR:-/tmp}/z-http2-e2e.XXXXXX") || exit 2
PID=""
cleanup() {
    if [ -n "$PID" ]; then
        kill -TERM "$PID" 2>/dev/null || true
        wait "$PID" 2>/dev/null || true
    fi
    rm -rf "$TMP"
}
trap cleanup EXIT HUP INT TERM

echo "== Z HTTP/2 h2c e2e (M3-29) =="

if ! ./z build tests/http2/server_main.z -o "$TMP/server" >"$TMP/build_server.log" 2>&1; then
    echo "http2 tests: BLOCKED (server build failed)"
    tail -20 "$TMP/build_server.log"
    exit 2
fi
if ! ./z build tests/http2/client_main.z -o "$TMP/client" >"$TMP/build_client.log" 2>&1; then
    echo "http2 tests: BLOCKED (client build failed)"
    tail -20 "$TMP/build_client.log"
    exit 2
fi

pass=0; fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; shift; for l in "$@"; do echo "     $l"; done; }

# --- A. python client → Z h2c server ---
"$TMP/server" >"$TMP/zsrv.out" 2>"$TMP/zsrv.err" &
PID=$!
ZPORT=""
i=0
while [ "$i" -lt 200 ]; do
    if grep -q '^PORT=' "$TMP/zsrv.out" 2>/dev/null; then
        ZPORT=$(sed -n 's/^PORT=//p' "$TMP/zsrv.out" | head -1)
        break
    fi
    i=$((i + 1)); sleep 0.05
done
if [ -z "$ZPORT" ]; then
    echo "http2 tests: BLOCKED (Z server did not print PORT=)"
    tail -10 "$TMP/zsrv.err"
    exit 2
fi
echo "Z server port: $ZPORT"
prev=""; stable=1
for run in 1 2 3; do
    out="$TMP/py.$run.out"
    if python3 tests/http2/client.py "$ZPORT" >"$out" 2>"$TMP/py.$run.err"; then
        [ "$run" -eq 1 ] && ok "python client vs Z server (multi-stream)"
    else
        bad "python client #$run" "$(tail -15 "$out")" "$(tail -5 "$TMP/py.$run.err")"
        continue
    fi
    if [ -n "$prev" ] && ! cmp -s "$prev" "$out"; then stable=0; fi
    prev="$out"
done
[ "$stable" -eq 1 ] && ok "3x python client output identical" || bad "3x python client output stable"
pc="$TMP/py.1.out"
for pat in stream1_get_ok stream3_post_echo_ok stream5_404_ok out_of_order_ok huffman_ok dynamic_table_ok continuation_ok padded_priority_ok flow_control_ok h2_py_client_ok; do
    if grep -qx -- "$pat" "$pc" 2>/dev/null; then ok "$pat"; else bad "$pat" "missing in python output"; fi
done
kill -TERM "$PID" 2>/dev/null || true
wait "$PID" 2>/dev/null
PID=""

# --- B. Z client → python h2c server ---
python3 tests/http2/server.py >"$TMP/pysrv.out" 2>"$TMP/pysrv.err" &
PID=$!
PPORT=""
i=0
while [ "$i" -lt 200 ]; do
    if grep -q '^PORT=' "$TMP/pysrv.out" 2>/dev/null; then
        PPORT=$(sed -n 's/^PORT=//p' "$TMP/pysrv.out" | head -1)
        break
    fi
    i=$((i + 1)); sleep 0.05
done
if [ -z "$PPORT" ]; then
    echo "http2 tests: BLOCKED (python server did not print PORT=)"
    tail -10 "$TMP/pysrv.err"
    exit 2
fi
echo "python server port: $PPORT"
prev=""; stable=1
for run in 1 2 3; do
    out="$TMP/zc.$run.out"
    if "$TMP/client" "$PPORT" >"$out" 2>"$TMP/zc.$run.err"; then
        [ "$run" -eq 1 ] && ok "Z client vs python h2c server"
    else
        bad "Z client #$run" "$(tail -10 "$out")" "$(tail -5 "$TMP/zc.$run.err")"
        continue
    fi
    if [ -n "$prev" ] && ! cmp -s "$prev" "$out"; then stable=0; fi
    prev="$out"
done
[ "$stable" -eq 1 ] && ok "3x Z client output identical" || bad "3x Z client output stable"
zc="$TMP/zc.1.out"
for pat in h2c_status=200 h2c_body_ok=true h2c_client_ok; do
    if grep -qx -- "$pat" "$zc" 2>/dev/null; then ok "$pat"; else bad "$pat" "missing in Z client output"; fi
done

echo
echo "http2 tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
exit 0
