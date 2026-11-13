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
#   4) **PE 深度结构**（`tests/wingui/pe_deep.py`，D1..D4）：导入目录 RVA 确实落在
#      `.rdata` 内（描述符 / Name / ILT / IAT RVA 全部也在）；每个 IAT 槽未绑定且指向
#      `.rdata` 内合法的 hint/name 记录；节映射自洽（虚拟范围覆盖已写入的原始数据、
#      SizeOfImage 覆盖全部节、原始区间不重叠）；入口点首指令是合法函数序言（不是填充）。
#   5) 上面 4 条断言**不是空转**：`pe_deep.py --selftest` 在临时副本上篡改 5 处字节
#      （导入目录 RVA / IAT 槽 / SizeOfImage / 入口 RVA ×2），逐个断言被对应断言抓到。
#      只动临时副本，不碰仓库里的任何文件。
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

# ---------------------------------------------------------------------------
# 4) PE 深度结构断言（D1..D4，见 tests/wingui/pe_deep.py 头部的表）
# ---------------------------------------------------------------------------
if python3 tests/wingui/pe_deep.py "$EXE" >"$TMP/deep.txt" 2>"$TMP/deep.err"; then
    ok "PE deep structure: $(sed -e 's/^PE-DEEP ok: //' "$TMP/deep.txt")"
else
    bad "PE deep structure (pe_deep.py D1..D4)" "$(cat "$TMP/deep.err")"
fi

# ---------------------------------------------------------------------------
# 5) 上一条不是空转：在临时副本上篡改 5 处字节，每处必须被对应断言抓到
# ---------------------------------------------------------------------------
if python3 tests/wingui/pe_deep.py --selftest "$EXE" >"$TMP/deep_self.txt" 2>&1; then
    sed 's/^/     /' "$TMP/deep_self.txt"
    ok "PE deep assertions are not vacuous ($(tail -1 "$TMP/deep_self.txt"))"
else
    bad "PE deep assertions are vacuous or mutation was missed" "$(tail -8 "$TMP/deep_self.txt")"
fi

echo
echo "wingui tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
exit 0
