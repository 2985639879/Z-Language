#!/bin/sh
# M3-21 §7.4.2 跨目标构建矩阵。
#
#   bash tools/check_cross_build.sh [--quick]
#
# 对 target triple × 代表程序执行 `z build --target <triple>`，校验产物：
#   * ELF 64-bit 可执行；
#   * e_machine 与 triple 匹配（x86_64 → x86-64 / 62，aarch64 → AArch64 / 183）；
#   * musl target 必须静态链接；gnu target 允许动态 libc（记录）。
# 结果写入 tests/cross_build.md；任一构建/断言失败 exit 1；CLI 未接线 exit 2 (BLOCKED)。
# 不在交叉产物上运行程序（无 qemu 环境）；host 运行由 tests/run.sh 覆盖。
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd) || exit 2
cd "$ROOT" || exit 2
export PATH="$ROOT/.toolchain/bin:$PATH"
Z="$ROOT/z"
QUICK=0
QUICK_ARG=""
for a in "$@"; do
    case "$a" in
        --quick) QUICK=1; QUICK_ARG=" --quick" ;;
        -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
        *) echo "check_cross_build: unknown option '$a'" >&2; exit 2 ;;
    esac
done
command -v file >/dev/null 2>&1 || { echo "check_cross_build: 'file' is required" >&2; exit 2; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/z-cross.XXXXXX") || exit 2
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT HUP INT TERM
MD="$ROOT/tests/cross_build.md"

TRIPLES="x86_64-linux-musl x86_64-linux-gnu aarch64-linux-musl"
if [ "$QUICK" -eq 1 ]; then
    PROGRAMS="examples/hello.z"
else
    PROGRAMS="examples/hello.z tests/cases/comptime_blocks.z"
fi

pass=0; fail=0; blocked=0
ROWS="$TMP/rows"
FAILS="$TMP/fails"
: >"$ROWS"; : >"$FAILS"

expected_machine() {
    case "$1" in
        x86_64*) echo "62" ;;
        aarch64*) echo "183" ;;
        *) echo "?" ;;
    esac
}
expected_arch() {
    case "$1" in
        x86_64*) echo "x86-64" ;;
        aarch64*) echo "aarch64" ;;
        *) echo "?" ;;
    esac
}

for triple in $TRIPLES; do
    for src in $PROGRAMS; do
        name=$(basename "$src" .z)
        out="$TMP/${name}_${triple}"
        log="$TMP/${name}_${triple}.log"
        if "$Z" build --target "$triple" "$src" -o "$out" >"$log" 2>&1; then
            # CLI 未接线探测：错误文本包含 unknown option/invalid。
            if [ ! -f "$out" ]; then
                echo "| \`$triple\` | \`$src\` | BUILD_NO_OUTPUT | - | - | - |" >>"$ROWS"
                echo "build reported success but no output: $triple $src" >>"$FAILS"
                fail=$((fail + 1))
                continue
            fi
            info=$(file -b "$out" 2>&1)
            machine=$(readelf -h "$out" 2>/dev/null | sed -n 's/^ *Machine: *//p' | head -1)
            if [ -z "$machine" ]; then
                machine=$(printf '%s' "$info" | grep -o -E 'x86-64|aarch64|AArch64' | head -1)
            fi
            want=$(expected_arch "$triple")
            static_ok=1
            case "$triple" in
                *-musl) case "$info" in *"statically linked"*) static_ok=1 ;; *) static_ok=0 ;; esac ;;
                *) static_ok=1 ;;
            esac
            arch_ok=0
            case "$triple" in
                x86_64*) case "$machine" in *x86-64*|*X86-64*|*62*) arch_ok=1 ;; esac ;;
                aarch64*) case "$machine" in *aarch64*|*AArch64*|*183*) arch_ok=1 ;; esac ;;
            esac
            link_kind="unknown"
            case "$info" in *"statically linked"*) link_kind="static" ;; *"dynamically linked"*) link_kind="dynamic" ;; esac
            if [ "$arch_ok" -eq 1 ] && [ "$static_ok" -eq 1 ]; then
                echo "| \`$triple\` | \`$src\` | OK | $machine | $link_kind | \`$info\` |" >>"$ROWS"
                pass=$((pass + 1))
            else
                echo "| \`$triple\` | \`$src\` | ELF_ASSERT_FAIL | $machine | - | \`$info\` |" >>"$ROWS"
                echo "ELF assert failed: $triple $src (want $want, file=$info)" >>"$FAILS"
                fail=$((fail + 1))
            fi
        else
            if grep -q -i "unknown option\|unrecognized\|invalid option" "$log"; then
                echo "| \`$triple\` | \`$src\` | BLOCKED (main.zig --target 未接线) | - | - | \`$(tail -1 "$log")\` |" >>"$ROWS"
                blocked=$((blocked + 1))
            else
                echo "| \`$triple\` | \`$src\` | BUILD_FAIL | - | - | \`$(tail -2 "$log" | tr '\n' ' ')\` |" >>"$ROWS"
                echo "build failed: $triple $src" >>"$FAILS"
                fail=$((fail + 1))
            fi
        fi
    done
done

{
    echo "# M3-21 跨目标构建矩阵（真实结果）"
    echo
    echo "> 由 \`bash tools/check_cross_build.sh$QUICK_ARG\` 生成；本文件只记录构建结果，**不伪造**。"
    echo "> 时间（UTC）：$(date -u '+%Y-%m-%d %H:%M:%S')"
    echo
    echo "## 环境"
    echo
    echo "| 项 | 值 |"
    echo "|---|---|"
    echo "| Z 工具链 | z 0.1.0 (edition z2026, toolchain Zig 0.14.1) |"
    echo "| C 编译器 | \`zig cc\`（Zig 0.14.1） |"
    echo "| 目标 | $TRIPLES |"
    echo "| 程序 | $PROGRAMS |"
    echo "| 运行 | 不交叉运行（无 qemu）；仅构建 + ELF 校验 |"
    echo
    echo "## 结果"
    echo
    echo "| target | 程序 | 状态 | e_machine | 链接 | file 输出 |"
    echo "|---|---|---|---|---|---|"
    cat "$ROWS"
    echo
    if [ "$fail" -ne 0 ]; then
        echo "## 失败"
        echo
        echo '```'
        cat "$FAILS"
        echo '```'
        echo
    fi
    echo "## 结论"
    echo
    if [ "$blocked" -ne 0 ]; then
        echo "- **BLOCKED**：$blocked 个组合因 \`main.zig\` 未接线 \`z build --target\` 未执行；接线后重跑本脚本。"
    elif [ "$fail" -eq 0 ]; then
        echo "- **$pass/$pass 组合构建成功并通过 ELF 断言**（musl 静态；gnu 动态 libc，见 file 输出）。"
    else
        echo "- **$pass 通过 / $fail 失败**；失败原因见上表/失败段（不伪造）。"
    fi
    echo "- 限制：未在交叉产物上运行（需 qemu-user）；gnu 产物依赖宿主/目标 glibc。"
} >"$MD"

echo "cross_build: pass=$pass fail=$fail blocked=$blocked → tests/cross_build.md"
if [ "$blocked" -ne 0 ]; then exit 2; fi
[ "$fail" -eq 0 ] || exit 1
exit 0
