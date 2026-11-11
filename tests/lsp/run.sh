#!/bin/sh
# M3-70：`z lsp`（Language Server Protocol over stdio）端到端检查。
#
#   sh tests/lsp/run.sh
#
# 用一个脚本化 JSON-RPC 会话驱动 `z lsp`，断言 initialize 能力、诊断推送、
# 补全/悬停/跳转/格式化响应，以及「修好错误后诊断清空」。
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2
Z="$ROOT/zig-out/bin/z"
if [ ! -x "$Z" ]; then
    echo "lsp tests: BLOCKED (zig-out/bin/z missing; run: zig build --prefix ./zig-out)"
    exit 2
fi
if ! command -v python3 >/dev/null 2>&1; then
    echo "lsp tests: BLOCKED (python3 not found)"
    exit 2
fi
exec python3 "$ROOT/tests/lsp/session.py" "$Z"
