#!/bin/sh
# run_c10k.sh — build a ReleaseSafe HTTP server and run the M3-13 C10K probe.
#
#   bash benchmarks/http/run_c10k.sh [--quick] [--connections N]
#
# --quick uses 2000 connections (3 stable runs recommended); default 10000.
# The server is built from tests/http/server_main.z with `-O ReleaseSafe`,
# workers=4 (constructor + ZRT_HTTP_WORKERS=4) and
# ZRT_HTTP_MAX_CONNS = connections + 2000 (runtime caps at 65535).
# Client-side NOFILE is raised automatically by c10k.py; results are written to
# benchmarks/http/c10k.md. Exit: 0 pass, 1 probe failures, 2 setup/BLOCKED.
set -u

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2

Z=${Z:-"$ROOT/z"}
CONNECTIONS=""
QUICK=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --quick) QUICK=1 ;;
        --connections)
            shift
            [ "$#" -gt 0 ] || { echo "run_c10k: --connections requires N" >&2; exit 2; }
            CONNECTIONS=$1
            ;;
        -h|--help)
            sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            echo "run_c10k: unknown argument '$1'" >&2
            exit 2
            ;;
    esac
    shift
done
if [ -z "$CONNECTIONS" ]; then
    if [ "$QUICK" -eq 1 ]; then CONNECTIONS=2000; else CONNECTIONS=10000; fi
fi
case "$CONNECTIONS" in
    ''|*[!0-9]*) echo "run_c10k: invalid --connections '$CONNECTIONS'" >&2; exit 2 ;;
esac

command -v python3 >/dev/null 2>&1 || { echo "run_c10k: python3 required" >&2; exit 2; }
export PYTHONDONTWRITEBYTECODE=1
[ -x "$Z" ] || { echo "run_c10k: '$Z' is not executable (build ./z first)" >&2; exit 2; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/zc10k.XXXXXX") || exit 2
SPID=""
cleanup() {
    if [ -n "$SPID" ] && kill -0 "$SPID" 2>/dev/null; then
        kill -TERM "$SPID" 2>/dev/null || true
        i=0
        while [ "$i" -lt 50 ] && kill -0 "$SPID" 2>/dev/null; do
            sleep 0.1
            i=$((i + 1))
        done
        kill -KILL "$SPID" 2>/dev/null || true
    fi
    rm -rf "$TMP"
}
trap cleanup EXIT INT TERM

echo "== build ReleaseSafe server =="
if ! "$Z" build tests/http/server_main.z -O ReleaseSafe -o "$TMP/server" >"$TMP/build.log" 2>&1; then
    echo "run_c10k: BLOCKED: server build failed" >&2
    tail -20 "$TMP/build.log" >&2
    exit 2
fi
if [ ! -x "$TMP/server" ]; then
    echo "run_c10k: BLOCKED: server binary missing after build" >&2
    exit 2
fi

MAX_CONNS=$((CONNECTIONS + 2000))
[ "$MAX_CONNS" -le 65535 ] || MAX_CONNS=65535
export ZRT_HTTP_MAX_CONNS="$MAX_CONNS"
export ZRT_HTTP_WORKERS="${ZRT_HTTP_WORKERS:-4}"
export ZRT_HTTP_REACTORS="${ZRT_HTTP_REACTORS:-1}"
export ZRT_HTTP_IDLE_MS="${ZRT_HTTP_IDLE_MS:-30000}"
export C10K_SERVER_MODE="ReleaseSafe (z build -O ReleaseSafe)"
echo "== server: workers=$ZRT_HTTP_WORKERS reactors=$ZRT_HTTP_REACTORS idle_ms=$ZRT_HTTP_IDLE_MS max_conns=$ZRT_HTTP_MAX_CONNS =="

"$TMP/server" >"$TMP/server.stdout" 2>"$TMP/server.stderr" &
SPID=$!
PORT=""
i=0
while [ "$i" -lt 200 ]; do
    if [ -s "$TMP/server.stdout" ]; then
        PORT=$(head -n 1 "$TMP/server.stdout" | sed -n 's/^PORT=//p')
        [ -n "$PORT" ] && break
    fi
    if ! kill -0 "$SPID" 2>/dev/null; then break; fi
    sleep 0.05
    i=$((i + 1))
done
if [ -z "$PORT" ]; then
    echo "run_c10k: BLOCKED: server did not print PORT= (see stderr)" >&2
    tail -10 "$TMP/server.stderr" >&2
    exit 2
fi
echo "== server port $PORT; probing $CONNECTIONS connections =="

set +e
if [ "$QUICK" -eq 1 ]; then
    python3 benchmarks/http/c10k.py --server-port "$PORT" --connections "$CONNECTIONS" --quick
else
    python3 benchmarks/http/c10k.py --server-port "$PORT" --connections "$CONNECTIONS"
fi
RC=$?

# Graceful stop and report server-side counters.
kill -TERM "$SPID" 2>/dev/null || true
i=0
while [ "$i" -lt 100 ] && kill -0 "$SPID" 2>/dev/null; do
    sleep 0.05
    i=$((i + 1))
done
if kill -0 "$SPID" 2>/dev/null; then kill -KILL "$SPID" 2>/dev/null || true; fi
wait "$SPID" 2>/dev/null || true
SPID=""

if [ -f "$TMP/server.stderr" ]; then
    echo "== server stderr: $(wc -l < "$TMP/server.stderr") line(s); tail =="
    tail -3 "$TMP/server.stderr" || true
fi
if [ "$RC" -ne 0 ]; then
    echo "run_c10k: probe FAILED (exit $RC); see benchmarks/http/c10k.md" >&2
else
    echo "run_c10k: probe PASS"
fi
exit "$RC"
