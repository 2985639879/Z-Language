#!/bin/sh
# M3-76 gate: a Z program must build into a real Windows GUI executable.
#
#   sh tests/wingui/run.sh
#
# 判据：
#   1) `z build examples/win_gui.z --target x86_64-windows-gnu` 产出 PE32+ x86-64 可执行文件；
#   2) 该 .exe 的导入表包含 USER32.dll / GDI32.dll / KERNEL32.dll，
#      且导入 RegisterClassA/CreateWindowExA/ShowWindow/BeginPaint/TextOutA/StretchDIBits/
#      PeekMessageA/CreateDIBSection 等窗口与 GDI 函数；
#   3) 同一份 Z 源码在 Linux 上（headless 后端）跑通，说明其只用运行时契约 API。
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2
Z="$ROOT/zig-out/bin/z"
[ -x "$Z" ] || { echo "wingui tests: BLOCKED (zig-out/bin/z missing)"; exit 2; }
command -v python3 >/dev/null 2>&1 || { echo "wingui tests: BLOCKED (python3 missing)"; exit 2; }
TMP=$(mktemp -d "${TMPDIR:-/tmp}/z-wingui.XXXXXX") || exit 2
trap 'rm -rf "$TMP"' EXIT HUP INT TERM

pass=0; fail=0
ok() { pass=$((pass+1)); echo "ok   $1"; }
bad() { fail=$((fail+1)); echo "FAIL $1"; shift; [ $# -ge 1 ] && printf '%s\n' "$*" | sed 's/^/     /' | tail -10; }

EXE="$TMP/win_gui.exe"
if "$Z" build examples/win_gui.z -o "$EXE" --target x86_64-windows-gnu >"$TMP/build.log" 2>&1; then
    ok "cross-compiled examples/win_gui.z to x86_64-windows-gnu ($(wc -c < "$EXE") bytes)"
else
    bad "cross-compile win_gui.z" "$(cat "$TMP/build.log")"
    echo; echo "wingui tests: $pass passed, $fail failed"; exit 1
fi

if python3 tests/wingui/pe_imports.py "$EXE" >"$TMP/imports.txt" 2>"$TMP/pe.err"; then
    ok "output is a PE32+ x86-64 image"
else
    bad "PE header" "$(cat "$TMP/pe.err")"
fi

for dll in USER32.dll GDI32.dll KERNEL32.dll; do
    if grep -qx "DLL $dll" "$TMP/imports.txt"; then
        ok "imports $dll"
    else
        bad "imports $dll" "$(grep '^DLL ' "$TMP/imports.txt" | head -5)"
    fi
done

missing=""
for api in RegisterClassA CreateWindowExA ShowWindow BeginPaint EndPaint TextOutA StretchDIBits PeekMessageA DispatchMessageA CreateDIBSection UpdateWindow InvalidateRect DestroyWindow GetModuleHandleA; do
    grep -qx "API $api" "$TMP/imports.txt" || missing="$missing $api"
done
if [ -z "$missing" ]; then
    ok "window + GDI API imports present (14 checked)"
else
    bad "window/GDI API imports" "missing:$missing"
fi

if "$Z" run examples/win_gui.z >"$TMP/run.log" 2>&1 && grep -q "window closed" "$TMP/run.log"; then
    ok "same Z source runs on the Linux headless backend"
else
    bad "linux headless run" "$(tail -5 "$TMP/run.log")"
fi

echo
echo "wingui tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
exit 0
