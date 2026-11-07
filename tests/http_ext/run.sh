#!/bin/sh
# M3-1 HTTP 语义层 e2e（std.http_ext）：错误 JSON/分页/幂等/health/CORS。
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2
export PATH="$ROOT/.toolchain/bin:$PATH"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/z-http-ext.XXXXXX") || exit 2
SRV_PID=""
cleanup() {
    if [ -n "$SRV_PID" ]; then kill -TERM "$SRV_PID" 2>/dev/null || true; wait "$SRV_PID" 2>/dev/null || true; fi
    rm -rf "$TMP"
}
trap cleanup EXIT HUP INT TERM

echo "== Z HTTP semantic layer e2e (M3-1) =="
if ! ./z build tests/http_ext/server_main.z -o "$TMP/server" >"$TMP/build.log" 2>&1; then
    echo "http_ext tests: BLOCKED (server build failed)"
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
    echo "http_ext tests: BLOCKED (server did not print PORT=)"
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
    if python3 tests/http_ext/client.py "$PORT" >"$out" 2>"$TMP/client.$run.err"; then
        if [ "$run" -eq 1 ]; then ok "client (error/pagination/idempotency/health/CORS)"; fi
    else
        bad "client run #$run" "$(tail -15 "$out")" "$(tail -5 "$TMP/client.$run.err")"
        continue
    fi
    if [ -n "$prev" ] && ! cmp -s "$prev" "$out"; then stable=0; fi
    prev="$out"
done
[ "$stable" -eq 1 ] && ok "3x client output identical" || bad "3x client output stable"

if [ -n "$SRV_PID" ]; then
    kill -TERM "$SRV_PID" 2>/dev/null || true
    wait "$SRV_PID" 2>/dev/null
    srv_rc=$?
    SRV_PID=""
    if [ "$srv_rc" -eq 0 ]; then ok "server SIGTERM exit 0"; else bad "server SIGTERM" "rc=$srv_rc"; fi
fi

echo
echo "http_ext tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
exit 0
