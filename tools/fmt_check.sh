#!/bin/sh
# fmt_check.sh — CI gate for `z fmt` (§3.1.5, §15 "格式化" gate).
#
#   1. `z fmt --check` over every .z / .zui / .ztheme / z.pkg file in the repo tree,
#   2. two-pass idempotency proof on temporary copies:
#        format(format(x)) == format(x)   (byte identical)
#   3. format -> parse gate (task-29): a temporary copy is formatted and then
#        checked with `z check`; valid sources must stay valid.  Negative
#      fixtures (tests/negative) must stay invalid.  This catches layout bugs
#      that would corrupt code (e.g. dropped struct-init separators/`;`).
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
    DIRS="examples std gui theme tools tests benchmarks"
fi

FILES=""
for d in $DIRS; do
    [ -d "$d" ] || continue
    found=$(find "$d" -type f \( -name '*.z' -o -name '*.zui' -o -name '*.ztheme' \) | LC_ALL=C sort)
    if [ -n "$found" ]; then
        FILES="$FILES $found"
    fi
done
# The repository manifest lives at the root, outside the scanned DIRS.
if [ "$#" -eq 0 ] && [ -f z.pkg ]; then
    FILES="$FILES z.pkg"
fi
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
    tmpfile="$tmp/$(basename "$f")"
    cp "$f" "$tmpfile"
    if ! "$Z" fmt "$tmpfile" >/dev/null 2>"$tmp/err"; then
        echo "fmt_check: format failed: $f" >&2
        sed 's/^/    /' "$tmp/err" >&2
        bad=$((bad + 1))
        continue
    fi
    cp "$tmpfile" "$tmp/first"
    if ! "$Z" fmt "$tmpfile" >/dev/null 2>"$tmp/err"; then
        echo "fmt_check: second format failed: $f" >&2
        bad=$((bad + 1))
        continue
    fi
    if ! cmp -s "$tmp/first" "$tmpfile"; then
        echo "fmt_check: NOT IDEMPOTENT: $f" >&2
        diff -u "$tmp/first" "$tmpfile" | head -40 >&2 || true
        bad=$((bad + 1))
    fi
done
if [ "$bad" -ne 0 ]; then
    echo "fmt_check: $bad/$count file(s) failed idempotency" >&2
    status=1
fi

echo "== format -> parse gate (z check) =="
bad_parse=0
parse_count=0
for f in $FILES; do
    case "$f" in
        *.zui) continue ;;  # .zui is not a compilation unit for `z check`
        *.ztheme | z.pkg | */z.pkg) continue ;;  # config formats: canonical+idempotent only
        tests/lint/bad.z)
            # Intentionally non-compiling fixture used to exercise §18 lint rules
            # (the lint gate runs on raw source even when type checking fails).
            continue ;;
        tests/pkg/fixtures/* | tests/registry/fixtures/*)
            # Package/registry fixtures are only valid inside their project
            # context (z.pkg/z.lock + dependency roots); tests/pkg_run.sh and
            # tests/registry/run.sh build them end-to-end, so skip the standalone
            # parse gate for these files. They still go through canonical +
            # idempotency checks above.
            continue ;;
    esac
    parse_count=$((parse_count + 1))
    tmpfile="$tmp/p_$(echo "$f" | tr '/ ' '__')"
    cp "$f" "$tmpfile"
    if ! "$Z" fmt "$tmpfile" >/dev/null 2>&1; then
        echo "fmt_check: could not format for parse gate: $f" >&2
        bad_parse=$((bad_parse + 1))
        continue
    fi
    case "$f" in
        tests/negative/*)
            # Negative fixtures must stay invalid after formatting.
            if "$Z" check "$tmpfile" >/dev/null 2>"$tmp/err"; then
                echo "fmt_check: negative fixture became VALID after format: $f" >&2
                bad_parse=$((bad_parse + 1))
            fi
            ;;
        *)
            if ! "$Z" check "$tmpfile" >/dev/null 2>"$tmp/err"; then
                echo "fmt_check: formatted output FAILS z check: $f" >&2
                head -12 "$tmp/err" | sed 's/^/    /' >&2
                bad_parse=$((bad_parse + 1))
            fi
            ;;
    esac
done
if [ "$bad_parse" -ne 0 ]; then
    echo "fmt_check: $bad_parse/$parse_count formatted file(s) failed the format->parse gate" >&2
    status=1
fi

if [ "$status" -eq 0 ]; then
    echo "fmt_check: OK ($count files, canonical + idempotent + parseable)"
fi
exit "$status"
