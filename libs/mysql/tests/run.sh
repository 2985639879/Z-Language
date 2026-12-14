#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
Z_BIN=${Z_BIN:-"$ROOT/zig-out/bin/z"}
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/mysql/src" "$TMP/app"
cp "$ROOT/libs/mysql/z.pkg" "$TMP/mysql/z.pkg"
cp "$ROOT/libs/mysql/src/protocol.z" "$TMP/mysql/src/protocol.z"
cp "$ROOT/libs/mysql/src/mysql.z" "$TMP/mysql/src/mysql.z"
cp "$(dirname "$0")/mysql_test.z" "$TMP/app/mysql_test.z"
cp "$ROOT/libs/mysql/examples/basic.z" "$TMP/app/basic.z"
printf '%s\n' \
  '[package]' \
  'name = "mysql-tests"' \
  'version = "0.1.0"' \
  'edition = "z2026"' \
  '' \
  '[dependencies]' \
  'mysql = { path = "../mysql", version = "^0.1.0" }' \
  > "$TMP/app/z.pkg"
cd "$TMP/app"
"$Z_BIN" pkg update
"$Z_BIN" check basic.z
"$Z_BIN" test mysql_test.z
