#!/bin/sh
# Z M1 文本搜索基准（§8.2 / §19.2.3）。
#
# 对比三套实现，语料固定、模式长度 2/3/4/8/16/64：
#   1. Z `std.text.find`            —— C runtime SIMD 内核（zrt_str_find_simd）
#   2. Z 纯标量循环（基准内联实现） —— 朴素逐字节扫描
#   3. C libc `strstr`              —— 系统参考实现（同一语料）
#
# 语料由 python3 以固定种子（LCG, seed=20260101）确定性生成，全部实现结果做
# 三方一致性断言；输出 Markdown 表写入 benchmarks/text_search/results.md。
#
# 用法：
#   bash benchmarks/text_search/run.sh              # 完整基准
#   BENCH_QUICK=1 bash benchmarks/text_search/run.sh # 快速冒烟（小语料少迭代）
#
# 依赖：POSIX sh、python3（仅用于确定性语料生成与计时）、zig cc（编译 C 基线）。
# 编译器未就绪时脚本以非零退出并在 results.md 记录“未测量”，不伪造数据。

set -u

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2

export PATH="$ROOT/.toolchain/bin:$PATH"

if ! command -v python3 >/dev/null 2>&1; then
    echo "benchmark: ERROR: python3 is required (deterministic corpus + timing)" >&2
    exit 2
fi

PYTHONDONTWRITEBYTECODE=1 exec python3 "$ROOT/benchmarks/text_search/bench_driver.py" "$@"
