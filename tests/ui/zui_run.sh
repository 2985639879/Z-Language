#!/bin/sh
# M3-31 .zui -> std.gui headless e2e (tooling-owned; prefix zui_).
#
#   sh tests/ui/zui_run.sh
#
# Emits tests/ui/zui_demo.zui with `z ui emit-z`, rewrites `import gui;` to
# `import std.gui as gui;` (e2e convention documented in gui/README.md), appends
# a main that mounts/layouts/renders the tree, asserts a pixel + text pixels,
# injects mouse/key, dispatches the registered click handler and checks
# frame_count; builds and runs it 3 times. Also asserts emit-z idempotence.
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2
Z=${Z:-"$ROOT/z"}
[ -x "$Z" ] || { echo "zui test: ERROR: $Z not executable" >&2; exit 2; }
TMP=$(mktemp -d "${TMPDIR:-/tmp}/zui_run.XXXXXX") || exit 2
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT HUP INT TERM

fail() { echo "zui test: FAIL: $*" >&2; exit 1; }

echo "== emit-z tests/ui/zui_demo.zui (twice, idempotence) =="
"$Z" ui emit-z tests/ui/zui_demo.zui >"$TMP/emit1.z" 2>"$TMP/emit.err" ||
    { cat "$TMP/emit.err" >&2; fail "emit-z failed"; }
"$Z" ui emit-z tests/ui/zui_demo.zui >"$TMP/emit2.z" 2>>"$TMP/emit.err" ||
    { cat "$TMP/emit.err" >&2; fail "emit-z second run failed"; }
cmp -s "$TMP/emit1.z" "$TMP/emit2.z" || fail "emit-z is not byte-idempotent"
"$Z" ui emit-z tests/ui/zui_demo.zui -o "$TMP/emit_o.z" 2>>"$TMP/emit.err" ||
    { cat "$TMP/emit.err" >&2; fail "emit-z -o failed"; }
cmp -s "$TMP/emit1.z" "$TMP/emit_o.z" || fail "emit-z -o output differs from stdout output"

# e2e convention: generated code imports the logical module `gui`; the test
# project has no `gui` module, so resolve it to stdlib's std.gui with an alias.
awk '
    /^import gui;$/ { print "import std.gui as gui;"; print "import std.io;"; next }
    { print }
' "$TMP/emit1.z" >"$TMP/zui_demo.z"
grep -q '^import std.gui as gui;$' "$TMP/zui_demo.z" || fail "import rewrite missing"
grep -q '^import std.io;$' "$TMP/zui_demo.z" || fail "std.io import missing"

cat >>"$TMP/zui_demo.z" <<'Z'
fn click_demo() -> void {
    io.println("zui_handler_click");
}

fn fail(what: str) -> !void {
    io.print("zui_e2e_fail: ");
    io.println(what);
    return error.zui_e2e_failed;
}

fn main() -> !void {
    // Mount a fresh tree (consumes its Node) then layout/render another fresh
    // tree: std.gui keeps the mounted root in its singleton state.
    let ui = gui.gui_mount(build_UiDemo());
    if (ui.h == 0) {
        return fail("mount");
    }
    var root = build_UiDemo();
    gui.gui_layout((&mut root) as *mut gui.Node);
    gui.gui_render((&mut root) as *mut gui.Node);
    gui.gui_present();
    if (gui.gui_frame_count() == 0) {
        return fail("frame_count");
    }

    // Pixel assertion: explicit window bg prop #112233 -> 0xFF112233.
    let bg = gui.gui_pixel(0, 0);
    if (bg != 0xFF112233) {
        return fail("background_pixel");
    }
    // Text/shape pixels: at least one non-background pixel from label/button/input.
    // Text pixel: the first label is laid out near the top-left (padding 8);
    // scan that small region only (full-framebuffer scans are needlessly slow
    // and have hit runtime issues in the headless backend).
    var found = false;
    var y: i32 = 8;
    while (y < 40) {
        var x: i32 = 8;
        while (x < 96) {
            if (gui.gui_pixel(x, y) != bg) {
                found = true;
            }
            x += 1;
        }
        y += 1;
    }
    if (not found) {
        return fail("text_pixels");
    }

    // Inject events and poll them back.
    gui.gui_inject_mouse(10, 10, 1);
    gui.gui_inject_key(65);
    if (gui.gui_poll()) |event| {
        if (event.kind < 0) {
            return fail("event_kind");
        }
    } else {
        return fail("event_poll");
    }
    // Dispatch the handler bound by on_click (prints a marker for the e2e).
    gui.gui_register_handler("click_demo", click_demo);
    gui.gui_dispatch("click_demo");
    gui.gui_close();
    io.println("zui_e2e_ok");
}
Z

echo "== build generated Z file =="
"$Z" build "$TMP/zui_demo.z" -o "$TMP/zui_demo" >"$TMP/build.log" 2>&1 ||
    { tail -30 "$TMP/build.log" >&2; fail "generated code build failed"; }

echo "== run 3x =="
i=1
while [ "$i" -le 3 ]; do
    out=$(timeout 30 "$TMP/zui_demo" 2>"$TMP/run$i.err")
    rc=$?
    [ "$rc" -eq 0 ] || { cat "$TMP/run$i.err" >&2; fail "run $i exit $rc (stdout: $out)"; }
    printf '%s\n' "$out" | grep -q '^zui_e2e_ok$' || fail "run $i missing zui_e2e_ok"
    printf '%s\n' "$out" | grep -q '^zui_handler_click$' || fail "run $i handler not dispatched"
    i=$((i + 1))
done
echo "zui test: PASS (emit idempotent + build + 3 runs, pixels/events/handler verified)"
exit 0
