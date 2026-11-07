#!/bin/sh
# M2-10 HTTP/1.1 server end-to-end gate (RFC-0011).
#
#   bash tests/http/run.sh
#
# 启动 tests/http/server_main.z（port 0，读 stdout 的 PORT=<n>）并用 python3 客户端
# 覆盖 GET/参数/404/405/POST echo/keep-alive/chunked/并发 8/413/400/HEAD/SIGTERM 优雅退出，
# 以及 scope 取消退出路径；重复 3 次。仅 loopback；客户端/总脚本均有超时保护。
# 编译或运行时能力未就绪时报告 BLOCKED（exit 2），不伪造通过。

set -u

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2

export PATH="$ROOT/.toolchain/bin:$PATH"

if ! command -v python3 >/dev/null 2>&1; then
    echo "http tests: ERROR: python3 is required" >&2
    exit 2
fi

PYTHONDONTWRITEBYTECODE=1 exec python3 "$ROOT/tests/http/run.py" "$@"
