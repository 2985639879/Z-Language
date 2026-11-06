#!/bin/sh
# gen_zui_example.sh — print the `z ui dump` AST and the `z ui emit-z`
# compile-time Z transform of a .zui file, for manual review.
#
# Usage: tools/gen_zui_example.sh [file.zui]   (default: examples/todo.zui)
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
Z=${Z:-"$ROOT/z"}
FILE=${1:-"examples/todo.zui"}
cd "$ROOT"
echo "===== z ui dump $FILE ====="
"$Z" ui dump "$FILE"
echo
echo "===== z ui emit-z $FILE ====="
"$Z" ui emit-z "$FILE"
