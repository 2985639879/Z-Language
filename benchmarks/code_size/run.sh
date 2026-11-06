#!/bin/sh
# §5.4 双指标代码体积门禁（benchmarks/code_size）。
#
#   bash benchmarks/code_size/run.sh                    CI 门禁（需已提交 baseline.json）
#   bash benchmarks/code_size/run.sh --update-baseline \
#       --reason "<评审原因>" [--reviewed-by <name>]    维护者更新基线（需评审；CI 不调用）
#
# 双指标（逐程序，均 5%/10% 阈值）：
#   A. 生成 C 行数（主指标；单态化/代码生成膨胀，与运行时固定体积解耦）
#   B. 二进制字节数（含运行时/静态链接固定成本；运行时变更可评审重基线）
#   C. monomorph 计数（信息性：有变化会打印 ⚠，不单独 fail；预算由 E0510 管）
#
# 任一 A/B 增长 >5% → REVIEW（exit 1），>10% → BLOCK（exit 1）。
# 统计缺失/构建失败（含 E0510 预算）→ BLOCKED，不写假数。
#
# 依赖：POSIX sh、python3。编译器由 ./z wrapper 按需构建。

set -u

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2

export PATH="$ROOT/.toolchain/bin:$PATH"

if ! command -v python3 >/dev/null 2>&1; then
    echo "code_size: ERROR: python3 is required" >&2
    exit 2
fi

PYTHONDONTWRITEBYTECODE=1 exec python3 "$ROOT/benchmarks/code_size/bench_driver.py" "$@"
