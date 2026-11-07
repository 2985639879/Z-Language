#!/bin/sh
# §8.4 安全检查开销基准（spec §8.4.2 / §8.4.5）。
#
# 默认（M2-22 方法学 v4）：safe Z 生成 C vs **手写 C 基线**（循环形态与 Z 生成 C 同形）
# + ablated（研究用）三变体；同旗标/同一 runtime 对象；taskset -c 0（若可用）、
# warmup 丢弃、每批 21 轮交错中位数+IQR、3 次独立完整测量；checksum 每轮硬校验。
# 写入 benchmarks/safety/results.md「M2-22 方法学 v4」小节与 docs/safety-checks.md §12；
# 历史小节（M2-14…M2-18 v3）保留不动。
#
# 用法：
#   bash benchmarks/safety/run.sh                # v4 完整测量（写 results/docs）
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
PYTHONDONTWRITEBYTECODE=1 exec python3 "$ROOT/benchmarks/safety/bench_v4.py" $ARGS
