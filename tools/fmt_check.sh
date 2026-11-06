#!/bin/sh
# fmt_check.sh — CI gate for `z fmt` (§3.1.5, §15 "格式化" gate).
#
#   1. `z fmt --check` over every .z / .zui source in the repo tree,
#   2. two-pass idempotency proof on temporary copies:
#        format(format(x)) == format(x)   (byte identical)
#
# Usage:  tools/fmt_check.sh [dir...]      (default: examples std gui tools)
# Env:    Z=/path/to/z   override the CLI (default: <repo>/z)
# Exit:   0 = clean, 1 = needs formatting / not idempotent, 2 = setup error.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

Z=${Z:-"$ROOT/z"}
if [ ! -x "$Z" ]; then
    echo "fmt_check: '$Z' is not executable (build with: ./z version)" >&2
    exit 2
fi

if [ "$#" -gt 0 ]; then
    DIRS="$*"
else
    DIRS="examples std gui tools tests benchmarks"
fi

FILES=""
for d in $DIRS; do
    [ -d "$d" ] || continue
    found=$(find "$d" -type f \( -name '*.z' -o -name '*.zui' \) | LC_ALL=C sort)
    if [ -n "$found" ]; then
        FILES="$FILES $found"
    fi
done
if [ -z "${FILES# }" ]; then
    echo "fmt_check: no .z/.zui files under: $DIRS" >&2
    exit 2
fi

status=0
count=$(echo $FILES | wc -w | tr -d ' ')

echo "== z fmt --check ($count files) =="
# shellcheck disable=SC2086
if ! "$Z" fmt --check $FILES; then
    echo "fmt_check: files above are not canonical (run: $Z fmt <file>...)" >&2
    status=1
fi

echo "== two-pass idempotency ($count files) =="
tmp=$(mktemp -d "${TMPDIR:-/tmp}/zfmt.XXXXXX")
trap 'rm -rf "$tmp"' EXIT INT TERM
bad=0
for f in $FILES; do
    cp "$f" "$tmp/once"
    if ! "$Z" fmt "$tmp/once" >/dev/null 2>"$tmp/err"; then
        echo "fmt_check: format failed: $f" >&2
        sed 's/^/    /' "$tmp/err" >&2
        bad=$((bad + 1))
        continue
    fi
    cp "$tmp/once" "$tmp/first"
    if ! "$Z" fmt "$tmp/once" >/dev/null 2>"$tmp/err"; then
        echo "fmt_check: second format failed: $f" >&2
        bad=$((bad + 1))
        continue
    fi
    if ! cmp -s "$tmp/first" "$tmp/once"; then
        echo "fmt_check: NOT IDEMPOTENT: $f" >&2
        diff -u "$tmp/first" "$tmp/once" | head -40 >&2 || true
        bad=$((bad + 1))
    fi
done
if [ "$bad" -ne 0 ]; then
    echo "fmt_check: $bad/$count file(s) failed idempotency" >&2
    status=1
fi

if [ "$status" -eq 0 ]; then
    echo "fmt_check: OK ($count files, format canonical + idempotent)"
fi
exit "$status"
