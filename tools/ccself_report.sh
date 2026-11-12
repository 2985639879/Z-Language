#!/bin/bash
# ccself_report.sh — `z build --cc=self`（Z 写的后端 / 自举路径）的**覆盖度报表**。
#
# 用法：
#   bash tools/ccself_report.sh                 # 表格 + 摘要
#   bash tools/ccself_report.sh --quiet         # 只打印摘要行（门禁用）
#   Z_SELF_BACKEND=/path/to/zself bash tools/ccself_report.sh
#
# 对 `tests/cases/*.z` 的每个正向用例做三件事：
#   1. 用**自举后端**编译：`z build --cc=self`（后端查找顺序：$Z_SELF_BACKEND → zig-out/bin/zself）；
#   2. 用**参考实现**编译同一文件：`z build`（C 前端 + zig cc）；
#   3. 两个产物各跑一次，比较 **stdout 逐字节** 与 **退出码**。
#
# 两个数字的含义（门禁 tests/selfhost/run.sh 第 42 块读 tests/selfhost/ccself_floor.txt 比对）：
#   compiles  = 自举后端**产出了可执行文件**的用例数（能不能编，不谈行为）；
#   identical = 自举产物与参考产物**行为完全一致**的用例数（stdout 逐字节相同 且 退出码相同）。
#   因此 identical ⊆ compiles；只有 compiles=yes 的用例才会做行为比较（没有二进制就无从比较）。
#
# 摘要行（唯一被门禁解析的行）：
#   ccself: compiles N/<总用例数>, identical M/<总用例数>
#
# 退出码：0 = 测量完成（数字齐了）；2 = 工具链/后端缺失或参数错误（**不打印任何 0 充数**）。
# 环境变量：Z（z 可执行文件）、Z_SELF_BACKEND、JOBS（并发数，默认 4）、CASE_TIMEOUT（单例秒数，默认 30）。
# 不在仓库里留任何产物：全部中间文件都在 mktemp 临时目录里，退出时删掉。
# ===
set -u

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd) || exit 2
cd "$ROOT" || exit 2

QUIET=0
for arg in "$@"; do
    case "$arg" in
        --quiet|-q)
            QUIET=1
            ;;
        -h|--help)
            awk 'NR > 1 { if ($0 ~ /^# ===/) exit; sub(/^# ?/, ""); print }' "$0"
            exit 0
            ;;
        *)
            printf 'ccself_report: unknown argument %s (only --quiet is accepted)\n' "$arg" >&2
            exit 2
            ;;
    esac
done

# --- 工具链 ---------------------------------------------------------------
Z=${Z:-"$ROOT/zig-out/bin/z"}
if [ ! -x "$Z" ]; then
    Z="$ROOT/z" # wrapper：会按需 zig build 出 zig-out/bin/z
fi
if [ ! -x "$Z" ]; then
    echo "ccself_report: no usable z CLI (looked at \$Z, zig-out/bin/z, ./z)" >&2
    exit 2
fi

# --- 自举后端：$Z_SELF_BACKEND → zig-out/bin/zself；都没有就**明确报缺**，不print假 0 ---
if [ -n "${Z_SELF_BACKEND:-}" ]; then
    BACKEND=$Z_SELF_BACKEND
elif [ -x "$ROOT/zig-out/bin/zself" ]; then
    BACKEND="$ROOT/zig-out/bin/zself"
else
    BACKEND=""
fi
if [ -z "$BACKEND" ] || [ ! -x "$BACKEND" ]; then
    cat >&2 <<EOF
ccself_report: bootstrap missing — no self-hosted backend (\`--cc=self\` backend) found.
  looked for: \$Z_SELF_BACKEND${Z_SELF_BACKEND:+ = $Z_SELF_BACKEND}
              $ROOT/zig-out/bin/zself
  build it once with: z build selfhost/calc.z -o zig-out/bin/zself
  (nothing measured: printing 0/N here would be a lie, so this exits 2 instead)
EOF
    exit 2
fi
export Z_SELF_BACKEND=$BACKEND

# 后端若是 zig-out/bin/zself 而源码比它新，数字会**偏低**（后端还是旧的）——明说，别让人误读。
# 门禁 tests/selfhost/run.sh 不受影响：它每次用本树现场构建的后端（见第 41/42 块）。
STALE=""
if [ -n "$(find "$ROOT/selfhost/calc.z" "$ROOT/std/selfexpr.z" -newer "$BACKEND" 2>/dev/null | head -1)" ]; then
    STALE="$BACKEND is older than selfhost/calc.z or std/selfexpr.z"
    {
        echo "ccself_report: WARNING: $STALE"
        echo "  the numbers below describe that stale binary; rebuild it with:"
        echo "    z build selfhost/calc.z -o zig-out/bin/zself"
        echo "  (or point Z_SELF_BACKEND at a fresh backend)"
    } >&2
fi

# --- 临时目录（唯一写入点；退出即删） -------------------------------------
TMP=$(mktemp -d "${TMPDIR:-/tmp}/z-ccself.XXXXXX") || exit 2
trap 'chmod -R u+w "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT HUP INT TERM
mkdir -p "$TMP/res" "$TMP/case"

CASE_TIMEOUT=${CASE_TIMEOUT:-30}
TO=()
if command -v timeout >/dev/null 2>&1; then
    TO=(timeout "$CASE_TIMEOUT")
fi

# --- 单个用例：编译 → 跑 → 比 -------------------------------------------------
measure_case() {
    local src=$1 name=$2
    local d="$TMP/case/$name"
    mkdir -p "$d" || return 0
    local compiles=no identical=no why="-" msg
    # 1) 自举后端：能不能编出可执行文件
    if "$Z" build --cc=self "$src" -o "$d/self.bin" >"$d/self.build" 2>&1 && [ -x "$d/self.bin" ]; then
        compiles=yes
    else
        # 取最有信息量的第一行：诊断（error[...]）或后端自己的拒绝原因（calc:/selfexpr:）
        msg=$(grep -m1 -E 'error\[|error:|calc:|selfexpr:' "$d/self.build" 2>/dev/null | cut -c1-96)
        [ -n "$msg" ] || msg=$(tail -1 "$d/self.build" 2>/dev/null | cut -c1-96)
        why="self build failed: ${msg:-no output}"
    fi
    # 2)+3) 参考实现编译同一文件，两个产物比 stdout（逐字节）+ 退出码
    if [ "$compiles" = yes ]; then
        if "$Z" build "$src" -o "$d/ref.bin" >"$d/ref.build" 2>&1 && [ -x "$d/ref.bin" ]; then
            "${TO[@]}" "$d/self.bin" >"$d/self.out" 2>"$d/self.err"
            local rc_self=$?
            "${TO[@]}" "$d/ref.bin" >"$d/ref.out" 2>"$d/ref.err"
            local rc_ref=$?
            if [ "$rc_self" -eq "$rc_ref" ] && cmp -s "$d/self.out" "$d/ref.out"; then
                identical=yes
            elif [ "$rc_self" -ne "$rc_ref" ]; then
                why="exit $rc_self vs reference $rc_ref"
            else
                why="stdout differs from reference"
            fi
        else
            why="reference build failed (repo/toolchain problem, not cc=self)"
        fi
    fi
    printf '%s %s %s %s\n' "$name" "$compiles" "$identical" "$why" >"$TMP/res/$name"
}

# --- 并发跑（每批 JOBS 个）；输出顺序由最后统一排序保证 -------------------
JOBS=${JOBS:-4}
case $JOBS in
    '' | *[!0-9]*) JOBS=4 ;;
esac
[ "$JOBS" -ge 1 ] || JOBS=1

TOTAL=0
running=0
for src in tests/cases/*.z; do
    [ -e "$src" ] || continue
    TOTAL=$((TOTAL + 1))
    measure_case "$src" "$(basename "$src" .z)" &
    running=$((running + 1))
    if [ "$running" -ge "$JOBS" ]; then
        wait
        running=0
    fi
done
wait

# --- 汇总 -----------------------------------------------------------------
NCOMP=0
NID=0
LIST="$TMP/results.txt"
: >"$LIST"
: >"$TMP/reasons.txt"
: >"$TMP/mismatch.txt"
for f in "$TMP"/res/*; do
    [ -e "$f" ] || continue
    read -r name compiles identical why <"$f" || continue
    printf '%s %s %s %s\n' "$name" "$compiles" "$identical" "$why" >>"$LIST"
    [ "$compiles" = yes ] && NCOMP=$((NCOMP + 1))
    [ "$identical" = yes ] && NID=$((NID + 1))
    if [ "$compiles" = no ]; then
        printf '%s\n' "${why#self build failed: }" >>"$TMP/reasons.txt"
    elif [ "$identical" = no ]; then
        printf '%s\n' "$name: $why" >>"$TMP/mismatch.txt"
    fi
done
LC_ALL=C sort -o "$LIST" "$LIST"

if [ "$QUIET" -eq 0 ]; then
    echo "# z: $Z"
    echo "# cc=self backend: $BACKEND"
    [ -n "$STALE" ] && echo "# backend STALE: $STALE — rebuild it (numbers below under-report)"
    echo "# cases: tests/cases/*.z ($TOTAL files)"
    echo "# commit: $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown), measured at $(date -Iseconds)"
    echo "# compiles  = the self-hosted compiler produced a binary"
    echo "# identical = that binary's stdout (byte for byte) and exit code match the reference compiler's binary"
    echo
    printf '%-32s | %-15s | %s\n' "case" "ccself-compiles" "behaves-identical"
    printf -- '---------------------------------+-----------------+------------------\n'
    while read -r name compiles identical why; do
        printf '%-32s | %-15s | %s\n' "$name" "$compiles" "$identical"
    done <"$LIST"
    if [ -s "$TMP/mismatch.txt" ]; then
        echo
        echo "# compiled but behaves differently (silent-wrong-code risk):"
        sed 's/^/  ! /' "$TMP/mismatch.txt"
    fi
    if [ -s "$TMP/reasons.txt" ]; then
        echo
        echo "# did not compile with --cc=self (reasons grouped):"
        LC_ALL=C sort "$TMP/reasons.txt" | uniq -c | sort -rn |
            awk '{ n = $1; $1 = ""; sub(/^ /, ""); printf "  %3dx %s\n", n, $0 }'
    fi
    echo
fi

printf 'ccself: compiles %d/%d, identical %d/%d\n' "$NCOMP" "$TOTAL" "$NID" "$TOTAL"
exit 0
