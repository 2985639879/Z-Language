#!/bin/sh
# §8.4 安全检查开销基准（spec §8.4.2 / §8.4.5）。
#
# 对比同一 kernel 的三种产物：
#   * safe+--stats  : 消除计数 + C 行数（不计时）
#   * safe          : ReleaseSafe 默认（产品模式，检查开启）计时
#   * --ablate-checks: 仅研究用的无检查基线（§8.4.4 禁止产品使用）计时
#
# 三模式 checksum 必须一致，否则失败且不写结果表；--stats/--ablate-checks
# 未就绪时输出 blocked（不伪造数据）。
#
# 用法：
#   bash benchmarks/safety/run.sh               # 完整测量 → benchmarks/safety/results.md
#   BENCH_QUICK=1 bash benchmarks/safety/run.sh # CI 冒烟 → results-quick.md
#
# 依赖：POSIX sh、python3。编译器由 ./z wrapper 按需构建。

set -u

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2

export PATH="$ROOT/.toolchain/bin:$PATH"

if ! command -v python3 >/dev/null 2>&1; then
    echo "safety benchmark: ERROR: python3 is required" >&2
    exit 2
fi

PYTHONDONTWRITEBYTECODE=1 exec python3 "$ROOT/benchmarks/safety/bench_driver.py" "$@"
