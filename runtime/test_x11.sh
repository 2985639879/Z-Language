#!/bin/sh
# M3-34 X11 backend e2e against a python mock X server (no real X server).
#
#   bash runtime/test_x11.sh
#
# Builds a small C probe (open/present/poll/close), starts runtime/x11_mock.py
# on /tmp/.X11-unix/X99 with a temporary MIT-MAGIC-COOKIE-1 Xauthority file,
# sets DISPLAY=:99 and checks the client request sequence / pixel / event
# mapping / clean shutdown for 3 stable runs. Also checks the headless fallback
# (DISPLAY unset, ZRT_UI_HEADLESS=1, and a dead DISPLAY -> headless + -4035).
#
# Requires: POSIX sh, python3, zig cc. Host only (mock is Linux Unix-socket).

set -u

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd) || exit 2
cd "$ROOT" || exit 2
export PATH="$ROOT/.toolchain/bin:$PATH"
export PYTHONDONTWRITEBYTECODE=1

if ! command -v python3 >/dev/null 2>&1; then
    echo "x11 tests: ERROR: python3 is required" >&2
    exit 2
fi
if ! command -v zig >/dev/null 2>&1; then
    echo "x11 tests: ERROR: zig not found in PATH" >&2
    exit 2
fi

TMP=$(mktemp -d "${TMPDIR:-/tmp}/z-x11-e2e.XXXXXX") || exit 2
SOCK=/tmp/.X11-unix/X99
COOKIE_HEX=00112233445566778899aabbccddeeff
AUTH="$TMP/Xauthority"
MPID=""
cleanup() {
    if [ -n "$MPID" ] && kill -0 "$MPID" 2>/dev/null; then
        kill -TERM "$MPID" 2>/dev/null || true
        wait "$MPID" 2>/dev/null || true
    fi
    rm -f "$SOCK"
    rm -rf "$TMP"
}
trap cleanup EXIT HUP INT TERM

pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; shift; for l in "$@"; do echo "     $l"; done; }

# ---- build probe ----
cat >"$TMP/probe.c" <<'EOF'
#include "zrt.h"
#include <stdio.h>
#include <string.h>

static zstr zs(const char *s) { return zstr_make((const uint8_t *)s, strlen(s)); }

int main(void) {
    uint64_t ui = zrt_ui_open(120, 80, zs("x11-test"));
    int mode = (int)zrt_ui_mode();
    int err = (int)zrt_ui_error();
    int i;
    printf("open mode=%d handle=%d error=%d\n", mode, ui != 0, err);
    if (ui == 0) return 1;
    zrt_ui_clear(ui, 0xFF112233u);
    zrt_ui_present(ui);
    for (i = 0; i < 200; i++) {
        zrt_ui_event ev;
        int rc = zrt_ui_poll(ui, &ev);
        if (rc == 1) {
            printf("event kind=%d a=%d b=%d c=%d d=%d\n", ev.kind, ev.a, ev.b, ev.c, ev.d);
            if (ev.kind == 3) break;
        } else if (rc < 0) {
            printf("poll_closed\n");
            break;
        }
        zrt_sleep_ns(5000000ull);
    }
    printf("frame_count=%llu\n", (unsigned long long)zrt_ui_frame_count(ui));
    zrt_ui_close(ui);
    printf("closed\n");
    return 0;
}
EOF
if ! zig cc -std=c11 -O2 -Wall -Wextra -Werror -pthread -I runtime \
        runtime/zrt.c "$TMP/probe.c" -o "$TMP/probe" >"$TMP/build.log" 2>&1; then
    echo "x11 tests: probe build failed" >&2
    tail -20 "$TMP/build.log" >&2
    exit 2
fi

# ---- temporary Xauthority (FamilyLocal + MIT-MAGIC-COOKIE-1) ----
python3 - "$AUTH" "$COOKIE_HEX" <<'PYEOF'
import socket, struct, sys
path, cookie_hex = sys.argv[1], sys.argv[2]
host = socket.gethostname().encode()
name = b"MIT-MAGIC-COOKIE-1"
data = bytes.fromhex(cookie_hex)
def pad(b):
    return b + b"\x00" * ((4 - len(b) % 4) % 4)
entry = struct.pack("<HHHHH", 0xFFFF, len(host), 0, len(name), len(data))
entry += pad(host) + pad(b"") + pad(name) + pad(data)
open(path, "wb").write(entry)
PYEOF

wait_socket() {
    i=0
    while [ "$i" -lt 200 ]; do
        [ -S "$SOCK" ] && return 0
        sleep 0.02
        i=$((i + 1))
    done
    return 1
}

prev=""
for run in 1 2 3; do
    rm -f "$SOCK"
    mkdir -p /tmp/.X11-unix 2>/dev/null || true
    MLOG="$TMP/mock.$run.log"
    python3 runtime/x11_mock.py --socket "$SOCK" --log "$MLOG" \
        --cookie "$COOKIE_HEX" --expect-pixel 0xFF112233 \
        --width 120 --height 80 --keycode 65 --mouse-x 7 --mouse-y 9 \
        --connections 1 --timeout 20 &
    MPID=$!
    if ! wait_socket; then
        bad "run $run: mock socket did not appear" "$(tail -5 "$MLOG" 2>/dev/null)"
        kill "$MPID" 2>/dev/null || true
        wait "$MPID" 2>/dev/null || true
        MPID=""
        continue
    fi
    OUT="$TMP/out.$run"
    DISPLAY=:99 XAUTHORITY="$AUTH" "$TMP/probe" >"$OUT" 2>"$TMP/err.$run"
    prc=$?
    wait "$MPID"
    mrc=$?
    MPID=""
    if [ "$prc" -ne 0 ]; then
        bad "run $run: probe exit $prc" "$(tail -8 "$OUT")" "$(tail -8 "$TMP/err.$run")"
        continue
    fi
    ok "run $run: probe exit 0"
    if [ "$mrc" -ne 0 ]; then
        bad "run $run: mock exit $mrc" "$(tail -12 "$MLOG")"
        continue
    fi
    ok "run $run: mock validation PASS"
    need() {
        if grep -qF -- "$2" "$3" 2>/dev/null; then ok "run $run: $1"; else bad "run $run: $1" "missing '$2' in $3"; fi
    }
    need "client open via X11" "open mode=1 handle=1 error=0" "$OUT"
    need "key event" "event kind=1 a=65" "$OUT"
    need "mouse event with window coords" "event kind=2 a=7 b=9" "$OUT"
    need "resize event" "event kind=4" "$OUT"
    need "close event" "event kind=3" "$OUT"
    need "frame count" "frame_count=1" "$OUT"
    need "closed cleanly" "closed" "$OUT"
    need "CreateWindow request" "CreateWindow" "$MLOG"
    need "WM_NAME request" "ChangeProperty WM_NAME title='x11-test'" "$MLOG"
    need "MapWindow request" "MapWindow" "$MLOG"
    need "SelectInput event mask" "SelectInput" "$MLOG"
    need "PutImage request" "PutImage" "$MLOG"
    need "PutImage pixel validation" "center_pixel=0x112233" "$MLOG"
    need "WM_DELETE ClientMessage sent" "send ClientMessage WM_DELETE_WINDOW" "$MLOG"
    need "DestroyWindow request" "DestroyWindow" "$MLOG"
    need "mock PASS" "mock result: PASS" "$MLOG"
    if [ -n "$prev" ] && ! cmp -s "$prev" "$OUT"; then
        bad "run $run: probe output differs from run 1" "$(diff -u "$prev" "$OUT" 2>/dev/null | head -10)"
    fi
    prev="$OUT"
done
if [ -n "$prev" ] && [ "$fail" -eq 0 ]; then
    ok "3x X11 probe output stable"
fi

# ---- headless/fallback modes ----
HEADLESS_OUT="$TMP/headless.out"
env -u DISPLAY -u ZRT_UI_HEADLESS -u XAUTHORITY "$TMP/probe" >"$HEADLESS_OUT" 2>&1
if grep -qF "open mode=0 handle=1 error=0" "$HEADLESS_OUT"; then
    ok "headless: DISPLAY unset -> mode 0 handle ok"
else
    bad "headless: DISPLAY unset -> mode 0" "$(head -3 "$HEADLESS_OUT")"
fi
DISPLAY=:99 ZRT_UI_HEADLESS=1 XAUTHORITY="$AUTH" "$TMP/probe" >"$TMP/headless2.out" 2>&1
if grep -qF "open mode=0 handle=1" "$TMP/headless2.out"; then
    ok "headless: ZRT_UI_HEADLESS=1 wins over DISPLAY"
else
    bad "headless: ZRT_UI_HEADLESS=1 wins" "$(head -3 "$TMP/headless2.out")"
fi
DISPLAY=:98 env -u ZRT_UI_HEADLESS XAUTHORITY="$TMP/missing-auth" "$TMP/probe" >"$TMP/fallback.out" 2>&1
if grep -qF "open mode=0 handle=1 error=-4035" "$TMP/fallback.out"; then
    ok "fallback: dead DISPLAY -> headless + UiX11 (-4035)"
else
    bad "fallback: dead DISPLAY -> headless + -4035" "$(head -3 "$TMP/fallback.out")"
fi

echo ""
echo "x11 tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
exit 0
