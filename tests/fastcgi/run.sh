#!/bin/sh
# M2-26 FastCGI 响应端 e2e（FCGI 1.0 记录协议；规范 §15.2）。
#
#   bash tests/fastcgi/run.sh
#
# 启动 tests/fastcgi/server_main.z（port 0）→ python raw-socket FastCGI 客户端：
#   GET params echo / POST body echo / FCGI_KEEP_CONN 两请求 /
#   >1MiB body 拒绝 / 坏 version 拒绝 / STDIN-before-BEGIN 协议错误。
# 客户端 3 次运行输出逐字节一致；最后 kill server 并汇总。
# runtime TCP listen/accept 未就绪时构建失败 → BLOCKED（exit 2，不伪造）。

set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2
export PATH="$ROOT/.toolchain/bin:$PATH"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/z-fastcgi-e2e.XXXXXX") || exit 2
SRV_PID=""
cleanup() {
    if [ -n "$SRV_PID" ]; then
        kill -TERM "$SRV_PID" 2>/dev/null || true
        wait "$SRV_PID" 2>/dev/null || true
    fi
    rm -rf "$TMP"
}
trap cleanup EXIT HUP INT TERM

echo "== Z FastCGI e2e (M2-26) =="

if ! ./z build tests/fastcgi/server_main.z -o "$TMP/server" >"$TMP/build.log" 2>&1; then
    if grep -qE "zrt_tcp_|undefined symbol|undefined reference" "$TMP/build.log"; then
        echo "fastcgi tests: BLOCKED (runtime zrt_tcp_* not implemented yet)"
    else
        echo "fastcgi tests: BLOCKED (server build failed)"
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
    echo "fastcgi tests: BLOCKED (server did not print PORT=)"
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
    if python3 tests/fastcgi/client.py "$PORT" >"$out" 2>"$TMP/client.$run.err"; then
        [ "$run" -eq 1 ] && ok "client (GET/POST/keep_conn/large/bad-version/stdin)"
    else
        bad "client run #$run" "$(tail -15 "$out")" "$(tail -5 "$TMP/client.$run.err")"
        continue
    fi
    if [ -n "$prev" ] && ! cmp -s "$prev" "$out"; then stable=0; fi
    prev="$out"
done
[ "$stable" -eq 1 ] && ok "3x client output identical" || bad "3x client output stable"

c="$TMP/client.1.out"
for pat in "get_ok" "post_ok" "keep_conn_ok" "large_body_rejected" "bad_version_rejected" "stdin_without_begin_rejected" "interleave_ok" "keep_after_mpx_ok" "fastcgi_client_ok"; do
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
echo "fastcgi tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
exit 0
