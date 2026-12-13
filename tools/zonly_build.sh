#!/bin/sh
# Z-only 构建脚本（M3-320 / 附 695）：**全程不调用 Zig**。
#
# 目标：证明自举链路在运行时**零 Zig 依赖** —— 用**已有的自举二进制 `zself`**（Z 写的后端）
# 把 Z 写的编译器/前端源码重新编成 Z 可执行文件（zself / zast / zdiag / zfmt / z），
# 并验证它们产出**与参考相同**的结果。
#
# 前置（一次性、固有）：第一个 zself 必须由 Zig 的参考通道产出（任何自举语言都需要初始编译器）。
# 之后每次构建都走本脚本 —— **不再需要 Zig**。
#
# 用法：
#   tools/zonly_build.sh [outdir]     # 默认 .tmp/zonly
# 产物：outdir/{zself,zast,zdiag,zfmt,z}
set -e
export LC_ALL=C
OUT=${1:-.tmp/zonly}
mkdir -p "$OUT"
ROOT=$(pwd)
ZS="$ROOT/zig-out/bin/zself"
[ -x "$ZS" ] || { echo "zonly: 缺少 zig-out/bin/zself（需要先由参考通道产出一次）"; exit 2; }
export TMPDIR="$OUT/tmp"; mkdir -p "$TMPDIR"

fail(){ echo "zonly: FAIL $*"; exit 1; }
ok(){ echo "ok $*"; }

# 0) 参考快照（格式化为 Z 化后用于产物对照）
"$ZS" "$OUT/zself" @selfhost/calc.z >/dev/null
chmod +x "$OUT/zself"
[ -x "$OUT/zself" ] || fail "编译 selfhost/calc.z 失败"
ok "zself 已重建（未调用 Zig）"

# 1) 解析/AST 工具（selfhost/ast.z → zast）
"$OUT/zself" "$OUT/zast" @selfhost/ast.z >/dev/null
chmod +x "$OUT/zast"
[ -x "$OUT/zast" ] || fail "编译 selfhost/ast.z 失败"
ok "zast 已重建"

# 2) 诊断工具（selfhost/diag.z → zdiag）
"$OUT/zself" "$OUT/zdiag" @selfhost/diag.z >/dev/null
chmod +x "$OUT/zdiag"
[ -x "$OUT/zdiag" ] || fail "编译 selfhost/diag.z 失败"
ok "zdiag 已重建"

# 3) 格式化工具（selfhost/fmt.z → zfmt）
"$OUT/zself" "$OUT/zfmt" @selfhost/fmt.z >/dev/null
chmod +x "$OUT/zfmt"
[ -x "$OUT/zfmt" ] || fail "编译 selfhost/fmt.z 失败"
ok "zfmt 已重建"

# 4) 统一 CLI（selfhost/z.z → z）
"$OUT/zself" "$OUT/z" @selfhost/z.z >/dev/null
chmod +x "$OUT/z"
[ -x "$OUT/z" ] || fail "编译 selfhost/z.z 失败"
ok "z（统一 CLI）已重建"

# 5) 自举定点：用刚重建的 zself 再产出 zself，应逐字节相同
"$OUT/zself" "$OUT/zself.next" @selfhost/calc.z >/dev/null
chmod +x "$OUT/zself.next"
[ -x "$OUT/zself.next" ] || fail "自举下一代编译失败"
cmp -s "$OUT/zself" "$OUT/zself.next" || fail "自举定点失败（两代 zself 不同）"
ok "自举定点：两代 zself 逐字节相同"

# 6) 编译能力抽查：hello.z 产物运行并输出正确
"$OUT/z" build "$OUT/hello.bin" @examples/hello.z >/dev/null
chmod +x "$OUT/hello.bin"
got=$("$OUT/hello.bin")
[ "$got" = "hello, Z!" ] || fail "hello 输出错误: [$got]"
ok "hello 编译运行正确"

# 7) fmt 幂等抽查：zfmt 对参考已格式化输入返回原文
"$OUT/zfmt" examples/hello.z > "$OUT/hello.fmt"
cmp -s examples/hello.z "$OUT/hello.fmt" || fail "zfmt 幂等不一致"
ok "zfmt 幂等一致"

echo "zonly: PASS —— 全部产物由已自举 zself 生成，运行期零 Zig 依赖"
