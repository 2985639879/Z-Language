#!/bin/sh
# 真机（Windows x64）PE 输出回归：把"同一程序编成 ELF 与 PE、在真机上跑 PE、逐字节比对 stdout+退出码"
# 这件事拆成两个可自动化的半程，中间那一步（下载到真机并执行）由调用方完成 —— 因为唯一的执行通道是
# `@local/dsh-windows-agent` 的 RPC（不是命令行），脚本不假装自己能做。
#
#   bash tools/win_verify_pe_output.sh --want      # 编 ELF/PE、跑 ELF、写出期望输出，并起一个 HTTP 服务供真机下载
#   #  → 在真机上：Invoke-WebRequest <打印出来的 URL> -OutFile C:\Windows\Temp\winprobe.exe; & 它; 记下 stdout/退出码
#   #  → 把真机输出写进 $TMP/winprobe/got.txt（退出码写 $TMP/winprobe/got.rc）
#   bash tools/win_verify_pe_output.sh --check     # 逐字节比对 want.txt vs got.txt（含退出码）
#
# 判据（与 tests/selfhost/run.sh 第 101 块同源）：PE 的 stdout 必须与 ELF **逐字节相同**、
# 退出码相同；另外 PE 的 .text 里 `0f 05`（syscall）必须为 0 —— 那条判据是"结构检查看不出、
# 只有真机能暴露"的那一类 bug（M3-288 的 `io.print_bool` 就是：编译通过、结构合法、真机输出空行）。
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd) || exit 2
cd "$ROOT" || exit 2
Z="$ROOT/zig-out/bin/z"
W="${TMPDIR:-/tmp}/winprobe"
export W
PORT=${WINPROBE_PORT:-18091}

if [ ! -x "$Z" ]; then
    echo "win_verify_pe_output: BLOCKED (zig-out/bin/z missing; run: zig build --prefix ./zig-out)"
    exit 2
fi

MODE=${1:---want}
case "$MODE" in
    --want | --check) : ;;
    *) echo "usage: $0 [--want|--check]" >&2; exit 2 ;;
esac

mkdir -p "$W" || exit 2
SRC="$W/winprobe.z"

# 探针程序：覆盖 PE 侧已经接通的全部 stdout 通道（字符串、换行、有符号/无符号十进制、布尔），
# 并且留一个非零退出码 —— 输出与退出码两边都要比。
cat > "$SRC" <<'ZEOF'
module main;

import std.io;
import std.text;
import std.core;

fn flag(b: bool) -> i32 {
    if (b) {
        return 1;
    }
    return 0;
}

fn main() -> i32 {
    io.print("winprobe");
    io.newline();
    io.print_int(42);
    io.newline();
    io.print_int(-7);
    io.newline();
    io.print_uint(18446744073709551615);
    io.newline();
    io.print_bool(1 == 0);
    io.newline();
    io.print_char('P');
    io.print_char('C');
    io.newline();
    io.print_int(flag(text.eql("abc", "abd")) as i64);
    io.print_int(core.max_i32(3, 9) as i64);
    io.newline();
    io.println("end");
    return 3;
}
ZEOF

if [ "$MODE" = "--want" ]; then
    # ELF：本机直接跑，得到期望输出与退出码
    if ! "$Z" build --cc=self "$SRC" -o "$W/winprobe.elf" >"$W/elf.log" 2>&1; then
        echo "win_verify_pe_output: FAIL (ELF build)"; tail -5 "$W/elf.log"; exit 1
    fi
    chmod +x "$W/winprobe.elf" 2>/dev/null || true
    "$W/winprobe.elf" >"$W/want.txt" 2>&1
    echo $? >"$W/want.rc"
    # PE：交叉编译到 Windows
    if ! "$Z" build --cc=self "$SRC" -o "$W/winprobe.exe" --target x86_64-windows-gnu >"$W/pe.log" 2>&1; then
        echo "win_verify_pe_output: FAIL (PE build)"; tail -5 "$W/pe.log"; exit 1
    fi
    # 第二个探针：**函数指针**（代码地址 = `lea rax,[rip+disp32]` + 重定位补丁、间接调用
    # `call rax`、结构体字段里的函数指针 + 经字段调用）。PE 的 ImageBase 与 ELF 不同，
    # 补丁解析错就会在真机上算错 —— 这一条只有真机能验。
    cat > "$W/winprobe_fn.z" <<'ZEOF'
module main;

import std.io;

fn dbl(x: i32) -> i32 {
    return x * 2;
}

fn inc(x: i32) -> i32 {
    return x + 1;
}

fn add(a: i32, b: i32) -> i32 {
    return a + b;
}

struct Api {
    unary: fn (i32) -> i32
    binary: fn (i32, i32) -> i32
}

fn apply(api: Api, a: i32, b: i32) -> i32 {
    return api.unary(a) + api.binary(a, b);
}

// 经 **`&mut` 引用形参**做字段调用：那种槽里存的是 pointee 地址，必须两次解引用。
// 这条以前读过相邻符号的帧槽（参考 11、本后端 20，退出码都是 0）—— 只有真机能验到位。
fn apply_mut(api: &mut Api, v: i32) -> i32 {
    let h: fn (i32) -> i32 = dbl;
    return api.unary(v);
}

fn main() -> i32 {
    let f: fn (i32) -> i32 = dbl;
    io.print_int(f(21) as i64);
    io.newline();
    var api: Api = Api { unary: inc, binary: add };
    io.print_int(apply(api, 10, 20) as i64);
    io.newline();
    api.unary = dbl;
    io.print_int(api.unary(50) as i64);
    io.newline();
    io.print_int(apply_mut(&mut api, 30) as i64);
    io.newline();
    return 7;
}
ZEOF
    if ! "$Z" build --cc=self "$W/winprobe_fn.z" -o "$W/winprobe_fn.exe" --target x86_64-windows-gnu >"$W/pefn.log" 2>&1; then
        echo "win_verify_pe_output: FAIL (fn-pointer PE build)"; tail -5 "$W/pefn.log"; exit 1
    fi
    "$Z" build "$W/winprobe_fn.z" -o "$W/winprobe_fn.elf" >>"$W/pefn.log" 2>&1 || {
        echo "win_verify_pe_output: FAIL (fn-pointer ELF build)"; tail -5 "$W/pefn.log"; exit 1
    }
    chmod +x "$W/winprobe_fn.elf" 2>/dev/null || true
    "$W/winprobe_fn.elf" >"$W/want_fn.txt" 2>&1
    echo $? >"$W/want_fn.rc"
    # 结构自检：PE .text 里不能出现 Linux 的 syscall（0f 05）
    python3 - "$W/winprobe.exe" "$W/winprobe_fn.exe" <<'PYEOF' || exit 1
import sys, struct, re
for path in sys.argv[1:]:
    d = open(path, 'rb').read()
    if d[:2] != b'MZ' or d[0x40:0x44] != b'PE\0\0':
        print('win_verify_pe_output: FAIL (no MZ/PE signature in %s)' % path); raise SystemExit(1)
    nsec = struct.unpack_from('<H', d, 0x46)[0]
    sh = 0x148
    for i in range(nsec):
        o = sh + i * 40
        name = d[o:o+8].rstrip(b'\0').decode(errors='replace')
        vsz, va, rsz, roff = struct.unpack_from('<IIII', d, o + 8)
        if name == '.text':
            text = d[roff:roff + rsz]
            n = len(re.findall(b'\x0f\x05', text))
            if n:
                print('win_verify_pe_output: FAIL (%d syscall bytes leaked into %s .text)' % (n, path))
                raise SystemExit(1)
PYEOF
    echo "win_verify_pe_output: want.txt written ($(wc -c <"$W/want.txt") bytes), expected exit $(cat "$W/want.rc")"
    echo "win_verify_pe_output: PE = $W/winprobe.exe ($(wc -c <"$W/winprobe.exe") bytes), .text has zero syscalls"
    rm -f "$W/got.txt" "$W/got.rc"
    # 供真机下载：后台起一个只读 HTTP 服务（真机侧用 Invoke-WebRequest 取 winprobe.exe）
    if command -v python3 >/dev/null 2>&1; then
        ( cd "$W" && exec python3 -m http.server "$PORT" --bind 0.0.0.0 >"$W/http.log" 2>&1 ) &
        echo "win_verify_pe_output: serving $W on port $PORT (pid $!)"
        echo "  真机侧：Invoke-WebRequest -Uri 'http://<本机IP>:$PORT/winprobe.exe' -OutFile 'C:\\Windows\\Temp\\winprobe.exe'"
        echo "          \$out = & 'C:\\Windows\\Temp\\winprobe.exe' 2>&1 | Out-String; \$LASTEXITCODE"
        echo "  把 \$out 原样写进 $W/got.txt（CRLF 会被规范化）、退出码写 $W/got.rc，然后跑 --check"
    else
        echo "win_verify_pe_output: (no python3; 自行把 $W/winprobe.exe 传到真机)"
    fi
    exit 0
fi

# --check：逐字节比对（把真机的 CRLF 规范化成 LF）
if [ ! -f "$W/want.txt" ]; then
    echo "win_verify_pe_output: FAIL (no want.txt; run --want first)"; exit 1
fi
if [ ! -f "$W/got.txt" ]; then
    echo "win_verify_pe_output: BLOCKED (no got.txt; run the PE on the real machine and save its stdout there)"
    exit 2
fi
sed -e 's/\r$//' "$W/got.txt" >"$W/got.norm"
if ! cmp -s "$W/want.txt" "$W/got.norm"; then
    echo "win_verify_pe_output: FAIL (stdout differs)"
    echo "--- want ---"; cat "$W/want.txt"
    echo "--- got ----"; cat "$W/got.norm"
    exit 1
fi
# 第二个探针（函数指针）
if [ -f "$W/want_fn.txt" ]; then
    if [ ! -f "$W/got_fn.txt" ]; then
        echo "win_verify_pe_output: BLOCKED (no got_fn.txt; run winprobe_fn.exe on the real machine too)"
        exit 2
    fi
    sed -e 's/\r$//' "$W/got_fn.txt" >"$W/got_fn.norm"
    if ! cmp -s "$W/want_fn.txt" "$W/got_fn.norm"; then
        echo "win_verify_pe_output: FAIL (fn-pointer stdout differs)"
        echo "--- want ---"; cat "$W/want_fn.txt"
        echo "--- got ----"; cat "$W/got_fn.norm"
        exit 1
    fi
    WANT_FN_RC=$(cat "$W/want_fn.rc" 2>/dev/null)
    GOT_FN_RC=$(cat "$W/got_fn.rc" 2>/dev/null)
    if [ -n "${GOT_FN_RC:-}" ] && [ "$WANT_FN_RC" != "$GOT_FN_RC" ]; then
        echo "win_verify_pe_output: FAIL (fn-pointer exit code $GOT_FN_RC vs expected $WANT_FN_RC)"; exit 1
    fi
fi

WANT_RC=$(cat "$W/want.rc" 2>/dev/null)
GOT_RC=$(cat "$W/got.rc" 2>/dev/null)
if [ -n "${GOT_RC:-}" ] && [ "$WANT_RC" != "$GOT_RC" ]; then
    echo "win_verify_pe_output: FAIL (exit code $GOT_RC vs expected $WANT_RC)"; exit 1
fi
echo "win_verify_pe_output: PASS (PE stdout byte-identical to ELF for io.* and fn pointers, exit ${GOT_RC:-$WANT_RC})"
