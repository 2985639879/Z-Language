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
#      另有一条 **ABI 断言**（7b）：`GetModuleHandleA` / `LoadLibraryA` /
#      `GetProcAddress` 的字符串形参在生成的 C 里必须是 `uint8_t*`（Win32 的 `LPCSTR`），
#      **不能**是 Z 的 `zstr`（两个字 / 16 字节聚合 → MS x64 按引用传递 → 真机上
#      Win32 收到的是结构体地址，`AcceptEx` 永远解析不到）。
#      **诚实性说明**：其中只有 GetOverlappedResult / CancelIoEx 是夹具独有的（zrt 基线
#      不导入，用同工具链编出的 GUI 程序导入表反证）；bind / setsockopt /
#      WaitForSingleObject 因为 zrt 自己也导入，断言只是「必要条件」，不能单独证明是
#      夹具在调用它们 —— 写在这里，免得把门禁读得太强。7b 同理：LoadLibraryA /
#      GetProcAddress 不在 zrt 基线里，GetModuleHandleA 在（zrt 自己就要它），
#      所以后者的导入表那一半只是必要条件，真正有区分力的是生成 C 的形参形状。
#      **注意**：以上 IOCP 条目只证明「编得过、连得上真 API、签名是 Win32 的形状」，
#      不证明能在 Windows 上跑通（仓库没有 Windows 机器；见 std/iocp.z 文件头的
#      「平台边界」）。
#   5) **新语言特性在 Windows 目标上的落地**（`tests/winrt/features_*.z`，共 4 个夹具）：
#      `defer`（块 + 语句形态，其中 defer 体里发真 Win32 调用）、`comptime` 块 +
#      编译期反射（@sizeOf/@alignOf/@fieldCount/@typeKind）、可选值 `?T`
#      （`text.find` / `orelse` / `.?`）、带载荷的错误集（`catch |e|` + `match`）、
#      块尾 `if` 值、64 位算术（u64 乘/移/比较）、字符字面量、`as` 窄化、`var`、
#      跨模块 import。断言分三层：
#        a) 4 个夹具都能交叉编译成 PE32+；
#        b) 它们依赖的 Win32 API（MessageBoxA / MessageBeep / GetTickCount64 /
#           GetACP / lstrlenA / GetSystemTimePreciseAsFileTime）**出现在导入表里，
#           且不在 zrt 基线**（用同一个 `z build` 编出的 examples/hello.z 反证），
#           所以断言不是空转 —— 是夹具自己把符号拉进来的；
#        c) `features_defer.exe` 的 `.text` 里数得到指向 MessageBeep / MessageBoxA /
#           GetTickCount64 的调用点（`pe_deep.py --iat-calls`，会跟过 mingw 的
#           `jmp [rip+IAT]` 本地 thunk）：MessageBeep **只出现在 defer 体里**，
#           它的调用点存在 = defer 体真的被发码。
#   6) **PE 深度结构**（`tests/wingui/pe_deep.py` 的 D1..D4）对这 4 个夹具全部通过：
#      导入目录在 `.rdata` 内 / IAT 槽指向合法 hint/name / 节映射自洽 / 入口是合法序言；
#      并由 `--selftest` 在临时副本上篡改 5 处字节反证断言非空转。
#      **诚实性说明**：以上全部是**静态**判据（本仓库没有 Windows 机器），只证明
#      「编得过、连得上、PE 结构自洽」，不证明能在 Windows 上跑通。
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

# 7b) ABI：`std/iocp.z` 的 WinApi 表里三个 `LPCSTR` 入口必须是**裸指针**形参。
#     判据用**生成的 C**（`--keep-c`，在临时目录里编，不写仓库的 build/）：
#       extern uint8_t* LoadLibraryA(uint8_t* name);          ← 现在（= LPCSTR，一个字）
#       extern uint8_t* LoadLibraryA(zstr name);             ← 修之前（两字聚合，按引用传）
#     三条正向断言 + 一条反向断言（一旦退回 zstr 形态，门禁立刻红）。
if [ "$iocp_ok" -eq 1 ] && [ -f "$TMP/iocp_accept.exe" ]; then
    mkdir -p "$TMP/abi"
    if ( cd "$TMP/abi" && "$Z" build "$ROOT/tests/winrt/iocp_accept.z" -o "$TMP/abi/iocp_accept.exe" \
            --target x86_64-windows-gnu --keep-c >"$TMP/abi/build.log" 2>&1 ) \
       && [ -f "$TMP/abi/build/iocp_accept.c" ]; then
        ABIC="$TMP/abi/build/iocp_accept.c"
        abi_bad=""
        for decl in "extern uint8_t* GetModuleHandleA(uint8_t* name);" \
                    "extern uint8_t* LoadLibraryA(uint8_t* name);" \
                    "extern uint8_t* GetProcAddress(uint8_t* mod, uint8_t* name);"; do
            grep -Fqx "$decl" "$ABIC" || abi_bad="$abi_bad [missing: $decl]"
        done
        # 反向：三个入口的形参一旦退回 Z 的 str（C 里是 zstr），就是 ABI 回归
        if grep -Eq '(GetModuleHandleA|LoadLibraryA|GetProcAddress)\(zstr' "$ABIC"; then
            abi_bad="$abi_bad [zstr-by-value: $(grep -E '(GetModuleHandleA|LoadLibraryA|GetProcAddress)\(zstr' "$ABIC" | head -3 | tr '\n' ' ')]"
        fi
        # 调用点同理：`get_proc` 的实参必须是 uint8_t*，不能是结构体地址
        grep -Fq 'uint8_t* (*gp)(uint8_t*, uint8_t*)' "$ABIC" || abi_bad="$abi_bad [get_proc call site is not (uint8_t*, uint8_t*)]"
        for sym in GetModuleHandleA LoadLibraryA GetProcAddress; do
            grep -qx "API $sym" "$TMP/iocp_imports.txt" || abi_bad="$abi_bad [not imported: $sym]"
        done
        if [ -z "$abi_bad" ]; then
            ok "IOCP LPCSTR params are bare char* in the generated C (not two-word zstr): GetModuleHandleA/LoadLibraryA/GetProcAddress(uint8_t*)"
        else
            bad "IOCP LPCSTR ABI (generated C)" "$abi_bad"
        fi
    else
        bad "IOCP LPCSTR ABI: could not keep generated C" "$(tail -5 "$TMP/abi/build.log")"
    fi
fi

# 8) 新语言特性在 Windows 目标上的落地（defer / comptime+反射 / ?T / 带载荷错误集 /
#    块尾 if 值 / 64 位算术 / 字符字面量 / as 窄化 / var / 跨模块 import）
FEAT_EXES=""
feat_ok=1
feat_n=0
for f in tests/winrt/features_defer.z tests/winrt/features_comptime.z \
    tests/winrt/features_optional.z tests/winrt/features_u64.z; do
    feat_n=$((feat_n + 1))
    base=$(basename "$f" .z)
    if "$Z" build "$f" -o "$TMP/$base.exe" --target x86_64-windows-gnu >"$TMP/feat.log" 2>&1; then
        FEAT_EXES="$FEAT_EXES $TMP/$base.exe"
    else
        feat_ok=0
        bad "feature fixture cross-compile: $f" "$(tail -6 "$TMP/feat.log")"
    fi
done
if [ "$feat_ok" -eq 1 ]; then
    ok "$feat_n new-feature fixtures (defer / comptime+reflection / ?T / u64+char) cross-compile to x86_64-windows-gnu"
fi

# 8b) 这些夹具依赖的 Win32 API 真的进了导入表，而且**不在 zrt 基线**里
#     （基线 = 同一个 `z build` 编出的 examples/hello.z），所以断言不是空转。
if [ "$feat_ok" -eq 1 ]; then
    : >"$TMP/base_imports.txt"
    if "$Z" build examples/hello.z -o "$TMP/zrt_baseline.exe" --target x86_64-windows-gnu >"$TMP/base.log" 2>&1; then
        python3 tests/wingui/pe_imports.py "$TMP/zrt_baseline.exe" >"$TMP/base_imports.txt" 2>/dev/null || true
    fi
    FEAT_IMPORTS="features_defer:MessageBoxA features_defer:MessageBeep features_defer:GetTickCount64
    features_comptime:GetACP features_optional:lstrlenA
    features_u64:GetSystemTimePreciseAsFileTime features_u64:GetTickCount64"
    feat_missing=""
    feat_baseline_hit=""
    feat_checked=0
    for pair in $FEAT_IMPORTS; do
        exe="${pair%%:*}"
        sym="${pair##*:}"
        feat_checked=$((feat_checked + 1))
        if [ ! -f "$TMP/$exe.exe" ]; then
            feat_missing="$feat_missing $exe!$sym(no exe)"
            continue
        fi
        if [ ! -f "$TMP/${exe}_imports.txt" ]; then
            python3 tests/wingui/pe_imports.py "$TMP/$exe.exe" >"$TMP/${exe}_imports.txt" 2>/dev/null || true
        fi
        grep -qx "API $sym" "$TMP/${exe}_imports.txt" || feat_missing="$feat_missing $exe!$sym"
        grep -qx "API $sym" "$TMP/base_imports.txt" && feat_baseline_hit="$feat_baseline_hit $sym"
    done
    if [ -n "$feat_missing" ]; then
        bad "feature fixtures: Win32 API imports" "missing:$feat_missing"
    elif [ -n "$feat_baseline_hit" ]; then
        bad "feature fixture imports are not fixture-specific" "zrt baseline already imports:$feat_baseline_hit"
    else
        ok "feature fixtures import $feat_checked Win32 APIs, none of them in the zrt baseline (so the assertions are not vacuous)"
    fi
fi

# 8c) defer 体真的发码：MessageBeep 只出现在 defer 体里，`.text` 里必须有一条指向它
#     IAT 槽的调用点（pe_deep.py --iat-calls 会跟过 mingw/lld 的 `jmp [rip+IAT]` thunk）。
if [ "$feat_ok" -eq 1 ] && [ -f "$TMP/features_defer.exe" ]; then
    defer_bad=""
    defer_counts=""
    for spec in USER32.dll:MessageBeep:1 USER32.dll:MessageBoxA:1 KERNEL32.dll:GetTickCount64:2; do
        dll="${spec%%:*}"
        rest="${spec#*:}"
        sym="${rest%%:*}"
        min="${rest##*:}"
        if ! out=$(python3 tests/wingui/pe_deep.py --iat-calls "$TMP/features_defer.exe" "$dll" "$sym" 2>&1); then
            defer_bad="$defer_bad $sym(not imported)"
            continue
        fi
        n=$(printf '%s\n' "$out" | sed -n 's/.*total=\([0-9]*\).*/\1/p')
        defer_counts="$defer_counts $sym=${n:-0}"
        [ "${n:-0}" -ge "$min" ] || defer_bad="$defer_bad $sym=${n:-0}(<$min)"
    done
    if [ -z "$defer_bad" ]; then
        ok "defer bodies really emit their Win32 calls (call sites:$defer_counts)"
    else
        bad "defer fixture call sites" "$defer_bad"
    fi
fi

# 8d) 4 个新夹具的 PE 深度结构（D1..D4），并用 --selftest 反证断言非空转
if [ "$feat_ok" -eq 1 ]; then
    deep_bad=""
    for e in $FEAT_EXES; do
        base=$(basename "$e" .exe)
        if ! python3 tests/wingui/pe_deep.py "$e" >"$TMP/deep_$base.txt" 2>&1; then
            deep_bad="$deep_bad $base"
            sed 's/^/     /' "$TMP/deep_$base.txt"
        fi
    done
    if [ -z "$deep_bad" ]; then
        ok "$feat_n feature fixtures pass PE deep structure (import dir inside .rdata / IAT hint-name / section map / entry prologue)"
    else
        bad "feature fixtures PE deep structure" "$deep_bad"
    fi
    if python3 tests/wingui/pe_deep.py --selftest "$TMP/features_defer.exe" >"$TMP/feat_self.txt" 2>&1; then
        sed 's/^/     /' "$TMP/feat_self.txt"
        ok "PE deep assertions are not vacuous ($(tail -1 "$TMP/feat_self.txt"))"
    else
        bad "PE deep assertions are vacuous or a mutation was missed" "$(tail -8 "$TMP/feat_self.txt")"
    fi
fi

echo
echo "winrt tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
exit 0