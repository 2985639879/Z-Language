#!/bin/sh
# §8.4 安全检查开销基准（spec §8.4.2 / §8.4.5）。
#
# 默认（M2-15 方法学 v2）：safe Z 生成 C vs **手写 C 基线** + ablated（研究用）三变体，
# 同编译旗标/同一 runtime 对象、交错 11 轮中位数、三模式 checksum 硬校验；写入
# benchmarks/safety/results.md 的「方法学 v2」小节与 docs/safety-checks.md §8。
# 历史 M2-14 及更早的 safe-vs-ablated 小节保留不动。
#
# 用法：
#   bash benchmarks/safety/run.sh                # v2 完整测量（写 results/docs）
#   BENCH_QUICK=1 bash benchmarks/safety/run.sh  # CI 冒烟（只打印、不改文件）
#   bash benchmarks/safety/run.sh --legacy       # 旧 v1 驱动（safe vs ablated，写 results.md）
#
# 依赖：POSIX sh、python3、zig（.toolchain/bin 由 wrapper 使用）。编译器由 ./z 按需构建。

set -u

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2

export PATH="$ROOT/.toolchain/bin:$PATH"

if ! command -v python3 >/dev/null 2>&1; then
    echo "safety benchmark: ERROR: python3 is required" >&2
    exit 2
fi

LEGACY=0
ARGS=""
for arg in "$@"; do
    case "$arg" in
        --legacy) LEGACY=1 ;;
        *) ARGS="$ARGS $arg" ;;
    esac
done

if [ "$LEGACY" -eq 1 ]; then
    # shellcheck disable=SC2086
    PYTHONDONTWRITEBYTECODE=1 exec python3 "$ROOT/benchmarks/safety/bench_driver.py" $ARGS
fi
# shellcheck disable=SC2086
PYTHONDONTWRITEBYTECODE=1 exec python3 "$ROOT/benchmarks/safety/bench_v2.py" $ARGS
