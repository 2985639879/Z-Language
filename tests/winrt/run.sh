#!/bin/sh
# M3-77 gate: the whole Z test corpus + examples must cross-compile to Windows.
#
#   sh tests/winrt/run.sh
#
# 判据：
#   1) tests/cases/*.z 与 examples/*.z **全部**能交叉编译成 x86_64-windows-gnu 可执行文件；
#   2) GUI 示例的 PE 导入 USER32/GDI32（窗口 + GDI 后端真的接上了）；
#   3) TLS/HTTPS 客户端示例的 PE 导入 WS2_32（WinSock）与 bcrypt（系统 CSPRNG）。
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2
Z="$ROOT/zig-out/bin/z"
[ -x "$Z" ] || { echo "winrt tests: BLOCKED (zig-out/bin/z missing)"; exit 2; }
command -v python3 >/dev/null 2>&1 || { echo "winrt tests: BLOCKED (python3 missing)"; exit 2; }
TMP=$(mktemp -d "${TMPDIR:-/tmp}/z-winrt.XXXXXX") || exit 2
trap 'rm -rf "$TMP"' EXIT HUP INT TERM

pass=0; fail=0
ok() { pass=$((pass+1)); echo "ok   $1"; }
bad() { fail=$((fail+1)); echo "FAIL $1"; shift; [ $# -ge 1 ] && printf '%s\n' "$*" | sed 's/^/     /' | tail -8; }

# 1) 全量语料
total=0; built=0; failed_list=""
for f in tests/cases/*.z examples/*.z; do
    total=$((total+1))
    out="$TMP/$(basename "$f" .z).exe"
    if "$Z" build "$f" -o "$out" --target x86_64-windows-gnu >"$TMP/b.log" 2>&1; then
        built=$((built+1))
    else
        failed_list="$failed_list $f"
    fi
done
if [ "$built" -eq "$total" ]; then
    ok "all $total corpus programs cross-compile to x86_64-windows-gnu"
else
    bad "corpus cross-compile ($built/$total)" "$failed_list"
fi

# 2) GUI 后端
if "$Z" build examples/win_gui.z -o "$TMP/gui.exe" --target x86_64-windows-gnu >"$TMP/g.log" 2>&1; then
    python3 tests/wingui/pe_imports.py "$TMP/gui.exe" >"$TMP/gui_imports.txt" 2>"$TMP/gui_pe.err" || true
    if grep -qx "DLL USER32.dll" "$TMP/gui_imports.txt" && grep -qx "DLL GDI32.dll" "$TMP/gui_imports.txt" \
       && grep -qx "API CreateWindowExA" "$TMP/gui_imports.txt"; then
        ok "GUI program imports USER32/GDI32 + CreateWindowExA"
    else
        bad "GUI imports" "$(head -6 "$TMP/gui_imports.txt")"
    fi
else
    bad "GUI cross-compile" "$(cat "$TMP/g.log")"
fi

# 3) 网络 + CSPRNG（TLS/HTTPS 客户端）
if "$Z" build examples/tls_probe.z -o "$TMP/tls.exe" --target x86_64-windows-gnu >"$TMP/t.log" 2>&1; then
    python3 tests/wingui/pe_imports.py "$TMP/tls.exe" >"$TMP/tls_imports.txt" 2>"$TMP/tls_pe.err" || true
    if grep -qx "DLL WS2_32.dll" "$TMP/tls_imports.txt" && grep -qx "DLL bcrypt.dll" "$TMP/tls_imports.txt"; then
        ok "TLS/HTTPS client imports WS2_32 (WinSock) + bcrypt (CSPRNG)"
    else
        bad "TLS client imports" "$(grep '^DLL ' "$TMP/tls_imports.txt" | head -8)"
    fi
else
    bad "TLS client cross-compile" "$(tail -5 "$TMP/t.log")"
fi

# 4) 同一份源码在 Linux 上仍全部可跑（回归保护）
if sh tests/run.sh >"$TMP/run.log" 2>&1 && grep -q "positive: 50/50" "$TMP/run.log"; then
    ok "linux e2e corpus still green (50/50)"
else
    bad "linux e2e corpus" "$(grep -E 'positive:|failed' "$TMP/run.log" | head -3)"
fi

# 5) 服务端程序（HTTP + WebSocket）也必须能交叉编译，且导入 WinSock 的监听/接受函数
srv_ok=1
for f in tests/http/server_main.z tests/ws/server_main.z; do
    base=$(basename "$(dirname "$f")")
    if ! "$Z" build "$f" -o "$TMP/srv_$base.exe" --target x86_64-windows-gnu >"$TMP/srv.log" 2>&1; then
        srv_ok=0
        bad "server cross-compile: $f" "$(tail -5 "$TMP/srv.log")"
    fi
done
if [ "$srv_ok" -eq 1 ]; then
    ok "HTTP + WebSocket server programs cross-compile to x86_64-windows-gnu"
    python3 tests/wingui/pe_imports.py "$TMP/srv_http.exe" >"$TMP/srv_imports.txt" 2>/dev/null || true
    if grep -qx "DLL WS2_32.dll" "$TMP/srv_imports.txt" \
       && grep -qx "API listen" "$TMP/srv_imports.txt" \
       && grep -qx "API accept" "$TMP/srv_imports.txt"; then
        ok "server imports WS2_32 winSock listen/accept"
    else
        bad "server WinSock imports" "$(grep -E '^(DLL|API (listen|accept|bind))' "$TMP/srv_imports.txt" | head -6)"
    fi
fi

echo
echo "winrt tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
exit 0
