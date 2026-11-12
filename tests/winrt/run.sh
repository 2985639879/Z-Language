#!/bin/sh
# M3-77 gate: the whole Z test corpus + examples must cross-compile to Windows.
#
#   sh tests/winrt/run.sh
#
# 判据：
#   1) tests/cases/*.z 与 examples/*.z **全部**能交叉编译成 x86_64-windows-gnu 可执行文件；
#   2) GUI 示例的 PE 导入 USER32/GDI32（窗口 + GDI 后端真的接上了）；
#   3) TLS/HTTPS 客户端示例的 PE 导入 WS2_32（WinSock）与 bcrypt（系统 CSPRNG）；
#   4) `std/iocp.z`（Windows IOCP 反应堆）的夹具能交叉编译，且 PE 导入 kernel32 的
#      IOCP 三件套（CreateIoCompletionPort / GetQueuedCompletionStatus /
#      PostQueuedCompletionStatus）+ 完成结果封装（GetOverlappedResult / CancelIoEx）
#      + worker join（WaitForSingleObject），以及 WS2_32 的重叠 I/O / 地址层入口
#      （WSARecv / WSASend / accept / bind / setsockopt）。
#      **诚实性说明**：其中只有 GetOverlappedResult / CancelIoEx 是夹具独有的（zrt 基线
#      不导入，用同工具链编出的 GUI 程序导入表反证）；bind / setsockopt /
#      WaitForSingleObject 因为 zrt 自己也导入，断言只是「必要条件」，不能单独证明是
#      夹具在调用它们 —— 写在这里，免得把门禁读得太强。
#      **注意**：以上 IOCP 条目只证明「编得过、连得上真 API」，不证明能在 Windows 上跑通
#      （仓库没有 Windows 机器；见 std/iocp.z 文件头的「平台边界」）。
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
# 不要硬编码正向用例数（语料会增长）：只要求 0 failed 且 RESULT: PASS
if sh tests/run.sh >"$TMP/run.log" 2>&1 && grep -q "RESULT: PASS" "$TMP/run.log"; then
    E2EN=$(grep -oE "positive: [0-9]+/[0-9]+" "$TMP/run.log" | head -1 | sed "s|positive: ||")
    ok "linux e2e corpus still green (positive $E2EN, RESULT: PASS)"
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

# 6) IOCP 反应堆（std/iocp.z）：真完成端口 + 真重叠 I/O 入口，只验证交叉编译与导入表
iocp_ok=1
for f in tests/winrt/iocp_reactor.z tests/winrt/iocp_accept.z; do
    base=$(basename "$f" .z)
    if ! "$Z" build "$f" -o "$TMP/$base.exe" --target x86_64-windows-gnu >"$TMP/iocp.log" 2>&1; then
        iocp_ok=0
        bad "IOCP fixture cross-compile: $f" "$(tail -5 "$TMP/iocp.log")"
    fi
done
if [ "$iocp_ok" -eq 1 ]; then
    ok "IOCP reactor fixtures cross-compile to x86_64-windows-gnu"
    python3 tests/wingui/pe_imports.py "$TMP/iocp_reactor.exe" >"$TMP/iocp_imports.txt" 2>/dev/null || true
    python3 tests/wingui/pe_imports.py "$TMP/iocp_accept.exe" >>"$TMP/iocp_imports.txt" 2>/dev/null || true
    if grep -qx "API CreateIoCompletionPort" "$TMP/iocp_imports.txt" \
       && grep -qx "API GetQueuedCompletionStatus" "$TMP/iocp_imports.txt" \
       && grep -qx "API PostQueuedCompletionStatus" "$TMP/iocp_imports.txt" \
       && grep -qx "API WSARecv" "$TMP/iocp_imports.txt" \
       && grep -qx "API WSASend" "$TMP/iocp_imports.txt" \
       && grep -qx "API accept" "$TMP/iocp_imports.txt"; then
        ok "IOCP fixtures import kernel32 IOCP trio + WS2_32 WSARecv/WSASend/accept"
    else
        bad "IOCP PE imports" "$(grep -E '^(DLL|API (CreateIoCompletionPort|GetQueuedCompletionStatus|PostQueuedCompletionStatus|WSARecv|WSASend|accept))' "$TMP/iocp_imports.txt" | head -8)"
    fi
fi

# 7) IOCP 补齐的入口：完成结果查询 / 取消 + 地址层 + worker join 的导入表断言
if [ "$iocp_ok" -eq 1 ]; then
    result_missing=""
    for sym in GetOverlappedResult CancelIoEx bind setsockopt WaitForSingleObject; do
        grep -qx "API $sym" "$TMP/iocp_imports.txt" || result_missing="$result_missing $sym"
    done
    if [ -n "$result_missing" ]; then
        bad "IOCP result/address/join imports" "missing:$result_missing"
    elif [ -f "$TMP/gui_imports.txt" ] \
         && { grep -qx "API GetOverlappedResult" "$TMP/gui_imports.txt" \
              || grep -qx "API CancelIoEx" "$TMP/gui_imports.txt"; }; then
        # GUI 程序（不碰 IOCP）也导入了它们 => 断言不再能区分「夹具在调用」，门禁失效
        bad "IOCP result APIs are not fixture-specific" "$(grep -E '^API (GetOverlappedResult|CancelIoEx)' "$TMP/gui_imports.txt")"
    else
        ok "IOCP fixtures import GetOverlappedResult/CancelIoEx (fixture-only) + bind/setsockopt/WaitForSingleObject"
    fi
fi

echo
echo "winrt tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
exit 0
