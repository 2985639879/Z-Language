#!/bin/sh
# M3-31 std.gui headless e2e：手写 Z fixture（node tree/layout/render/pixel/事件/handler），
# 3 次输出一致；若 tests/ui/zui_run.sh 存在（tooling 负责的 .zui emit-z e2e）则调用。

set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2
export PATH="$ROOT/.toolchain/bin:$PATH"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/z-ui-e2e.XXXXXX") || exit 2
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT HUP INT TERM

echo "== Z std.gui headless e2e (M3-31) =="

if ! ./z build tests/ui/gui_demo.z -o "$TMP/gui_demo" >"$TMP/build.log" 2>&1; then
    if grep -qE "zrt_ui_|undefined symbol|undefined reference" "$TMP/build.log"; then
        echo "ui tests: BLOCKED (runtime zrt_ui_* unavailable)"
    else
        echo "ui tests: BLOCKED (build failed)"
    fi
    tail -20 "$TMP/build.log"
    exit 2
fi

pass=0; fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; shift; for l in "$@"; do echo "     $l"; done; }

prev=""; stable=1
out="$TMP/out.1"
for run in 1 2 3; do
    o="$TMP/out.$run"
    if "$TMP/gui_demo" >"$o" 2>"$TMP/err.$run"; then
        [ "$run" -eq 1 ] && ok "gui_demo run (mount/layout/render/events)"
    else
        bad "gui_demo run #$run" "$(tail -15 "$o")" "$(tail -5 "$TMP/err.$run")"
        continue
    fi
    if [ -n "$prev" ] && ! cmp -s "$prev" "$o"; then stable=0; fi
    prev="$o"
done
[ "$stable" -eq 1 ] && ok "3x gui_demo output identical" || bad "3x gui_demo output stable"

need() {
    if grep -qF -- "$2" "$out" 2>/dev/null; then ok "$1"; else bad "$1" "missing '$2'"; fi
}
need "mount ok" "mount_ok=true"
need "frame count >= 1" "frame_count=1"
need "window bg pixel" "bg_pixel=4280295456"
need "label text pixel" "text_pixel_ok=true"
need "mouse event" "mouse_event=2,10,12"
need "key event" "key_event=1,65"
need "handler dispatch" "handler_called"
need "dispatch done" "dispatch_done"
need "demo ok" "gui_demo_ok"

if [ -f tests/ui/zui_run.sh ]; then
    if sh tests/ui/zui_run.sh >"$TMP/zui.log" 2>&1; then
        ok "tooling zui e2e (tests/ui/zui_run.sh)"
    else
        bad "tooling zui e2e" "$(tail -15 "$TMP/zui.log")"
    fi
else
    echo "note: tests/ui/zui_run.sh not present yet (tooling e2e pending)"
fi

echo
echo "ui tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
exit 0
