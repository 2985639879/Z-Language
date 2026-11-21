#!/bin/sh
# ---------------------------------------------------------------------------
# 真机（Windows）验证脚本 —— 需要在一台**真实的 Windows x64 机器**上运行。
#
#   前置：在 Windows 上安装 Zig 0.14.1 与本仓库，然后：
#       z build examples/hello.z -o hello.exe
#       sh tools/win_verify_real.sh            （在 Git Bash / MSYS2 / WSL 中均可）
#
#   **重要（如实说明，M3-288 更新）**：真机验证现已是常态，但**走的是另一条路** ——
#   `tools/win_verify_pe_output.sh`（在 Linux 侧编 ELF+PE、经 windows agent 把 .exe 送过去执行、
#   再把真机 stdout/退出码与 ELF **逐字节**比对）；那条路每一轮都在跑并报 PASS
#   （覆盖 io.* 含 print_char / std.text / std.core、函数指针含 &mut 接收者）。
#
#   而**本脚本自身**（在 Windows 机器上的 MSYS/Git-Bash 里就地跑）**仍然从未被执行过** ——
#   不要因为仓库里已有真机结论，就误以为这条路径也被验证了。
#   在它首次真机跑通之前，请把它当成"未验证的工具"，以 win_verify_pe_output.sh 为准。
# ---------------------------------------------------------------------------
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd) || exit 2
cd "$ROOT" || exit 2
Z="$ROOT/zig-out/bin/z"
[ -x "$Z" ] || { echo "win_verify_real: BLOCKED (zig-out/bin/z missing)"; exit 2; }

case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*) ;;
    *) echo "win_verify_real: BLOCKED (not running on Windows: $(uname -s))"; exit 2 ;;
esac

TMP=${TMPDIR:-/tmp}/z-winverify.$$
mkdir -p "$TMP" || exit 2
pass=0; fail=0
ok() { pass=$((pass+1)); echo "ok   $1"; }
bad() { fail=$((fail+1)); echo "FAIL $1 -- $2"; }

# 1) 最小程序真的能跑
if "$Z" build examples/hello.z -o "$TMP/hello.exe" >"$TMP/b1.log" 2>&1; then
    if out=$("$TMP/hello.exe" 2>&1); then
        case "$out" in
            *hello*|*Hello*) ok "hello.exe runs on real Windows and prints a greeting" ;;
            *) bad "hello.exe output" "unexpected: $out" ;;
        esac
    else
        bad "hello.exe run" "exit=$? (cross-compiled PE did not execute)"
    fi
else
    bad "hello.exe build" "$(tail -3 "$TMP/b1.log")"
fi

# 2) 控制台 + 文件 I/O
if [ -f tests/cases/fs.z ]; then
    if "$Z" build tests/cases/fs.z -o "$TMP/fs.exe" >"$TMP/b2.log" 2>&1 && "$TMP/fs.exe" >/dev/null 2>&1; then
        ok "file I/O case runs on real Windows"
    else
        bad "file I/O on real Windows" "$(tail -3 "$TMP/b2.log")"
    fi
fi

# 3) 线程 / scope / spawn
if [ -f tests/cases/concurrency.z ]; then
    if "$Z" build tests/cases/concurrency.z -o "$TMP/cc.exe" >"$TMP/b3.log" 2>&1 && "$TMP/cc.exe" >/dev/null 2>&1; then
        ok "concurrency case runs on real Windows"
    else
        bad "concurrency on real Windows" "$(tail -3 "$TMP/b3.log")"
    fi
fi

# 4) GUI（需要交互桌面；失败时如实记录，不当作通过）
if [ -f examples/win_gui.z ]; then
    if "$Z" build examples/win_gui.z -o "$TMP/gui.exe" >"$TMP/b4.log" 2>&1; then
        echo "note GUI built: $TMP/gui.exe (窗口是否真的显示需要人工确认)"
        ok "GUI binary builds for real Windows (visual confirmation is manual)"
    else
        bad "GUI build" "$(tail -3 "$TMP/b4.log")"
    fi
fi

# 5) 网络（WinSock）：绑定回环端口并立即退出
if [ -f tests/http/server_main.z ]; then
    if "$Z" build tests/http/server_main.z -o "$TMP/srv.exe" >"$TMP/b5.log" 2>&1; then
        ok "HTTP server binary builds; starting it is left to the operator (needs a free port)"
    else
        bad "HTTP server build" "$(tail -3 "$TMP/b5.log")"
    fi
fi

echo
echo "win_verify_real: $pass passed, $fail failed (artifacts in $TMP)"
[ "$fail" -eq 0 ] || exit 1
exit 0
