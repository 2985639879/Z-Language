#!/bin/sh
# M2-10 HTTP keep-alive 吞吐基准（RFC-0011；诚实数据，不设门禁）。
#
#   bash benchmarks/http/run.sh [--requests N]
#
# 构建 tests/http/server_main.z（port 0），python3 客户端测 keep-alive 单连接与
# 并发 8 连接的 req/s 与 p50/p99，写入 benchmarks/http/results.md。
# 仅 loopback；客户端/服务端均有超时保护；不产生性能门禁（§15.2.4 属 M3）。

set -u

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2

export PATH="$ROOT/.toolchain/bin:$PATH"

if ! command -v python3 >/dev/null 2>&1; then
    echo "http benchmark: ERROR: python3 is required" >&2
    exit 2
fi

PYTHONDONTWRITEBYTECODE=1 exec python3 "$ROOT/benchmarks/http/run.py" "$@"
