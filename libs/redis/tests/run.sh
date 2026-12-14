#!/usr/bin/env bash
set -euo pipefail
export PATH=/home/ZLanguage/.toolchain/bin:$PATH
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
Z_BIN=${Z_BIN:-"$ROOT/z"}
TMP=$(mktemp -d /tmp/z-redis-test.XXXXXX)
trap 'rm -rf "$TMP"' EXIT
cp "$ROOT/libs/redis/tests/redis_test.z" "$TMP/redis_test.z"
REL=$(realpath --relative-to="$TMP" "$ROOT/libs/redis")
cat >"$TMP/z.pkg" <<EOF
[package]
name = "redis-tests"
version = "0.1.0"
edition = "z2026"

[dependencies]
redis = { path = "$REL", version = "^0.1.0" }
EOF
(cd "$TMP" && "$Z_BIN" pkg update >/dev/null)
"$Z_BIN" test "$@" "$TMP/redis_test.z"
