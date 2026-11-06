#!/bin/sh
# §5.4 单态化代码体积门禁（benchmarks/code_size）。
#
#   bash benchmarks/code_size/run.sh                    CI 门禁（需已提交 baseline.json）
#   bash benchmarks/code_size/run.sh --update-baseline  维护者更新基线（需评审；CI 不调用）
#
# 每个程序用 `z build -O ReleaseSafe --stats` 构建，采集二进制字节数、C 行数、
# monomorph 实例计数，并与 committed baseline 比较：体积增长 >5% → REVIEW（exit 1），
# >10% → BLOCK（exit 1）。统计缺失/构建失败（含 E0510 预算）→ BLOCKED，不写假数。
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
