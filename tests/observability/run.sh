#!/bin/sh
# M2-11 可观测性 e2e（RFC-0012）：日志 / x-request-id / Prometheus metrics。
#   bash tests/observability/run.sh
# 启动 tests/observability/server_main.z（port 0，stdout 打印 PORT=<n>），python3 客户端
# 断言日志格式、request id 生成与传播、/metrics 内容；3 次循环；仅 loopback。
# 编译/运行能力未就绪时报告 BLOCKED（exit 2），不伪造结果。

set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2
export PATH="$ROOT/.toolchain/bin:$PATH"
if ! command -v python3 >/dev/null 2>&1; then
    echo "observability tests: ERROR: python3 is required" >&2
    exit 2
fi
PYTHONDONTWRITEBYTECODE=1 exec python3 "$ROOT/tests/observability/run.py" "$@"
