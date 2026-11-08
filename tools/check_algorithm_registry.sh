#!/bin/sh
# check_algorithm_registry.sh — verify std/algorithms/registry.md entries against
# the actual std/*.z implementation modules (spec §2.5).
#
# For every backticked entry in the "入口" (entry) column of the registry tables
# we split relative forms (`std.text.find`, `std.text.find_from / find_in`,
# `std.core.min_* / max_*`) and check that:
#   * the implementation module `std/<module>.z` exists, and
#   * the function/method name (or wildcard prefix) appears in that module.
# Missing modules/functions make the gate fail (exit 1); hits are printed too.
#
# Usage: tools/check_algorithm_registry.sh
# Env:   REG=/path/to/registry.md (default: std/algorithms/registry.md)
# Exit:  0 = all registered entries found, 1 = missing entries, 2 = setup error.
set -u

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT" || exit 2
REG=${REG:-std/algorithms/registry.md}
if [ ! -f "$REG" ]; then
    echo "algorithm registry: '$REG' not found" >&2
    exit 2
fi

tmp=$(mktemp -d "${TMPDIR:-/tmp}/zalgreg.XXXXXX")
trap 'rm -rf "$tmp"' EXIT INT TERM

# Entry column is the third `|`-separated field (empty, name, entry, ...).
# Emit `cell_id<TAB>token` so relative entries (`ends_with`, `max_*`, ...) can
# inherit the module from the previous token in the same table cell.
awk -F'|' '/^[[:space:]]*\|/ {
    n = split($3, parts, "`");
    for (i = 2; i <= n; i += 2) {
        if (parts[i] ~ /[^[:space:]]/) print NR "\t" parts[i];
    }
}' "$REG" > "$tmp/entries"
if [ ! -s "$tmp/entries" ]; then
    echo "algorithm registry: no backticked entries found in $REG" >&2
    exit 2
fi

hits=0
misses=0
check_entry() {
    entry=$1
    module=$2
    name=$3
    if [ -z "$module" ]; then
        miss "$entry" "no std.<module> prefix"
        return
    fi
    file="std/${module}.z"
    if [ ! -f "$file" ]; then
        miss "$entry" "module file $file not found"
        return
    fi
    if [ -z "$name" ]; then
        hit "$entry" "$file (module)"
        return
    fi
    last=${name##*.}
    case "$last" in
        *'*')
            prefix=${last%%\**}
            if [ -z "$prefix" ]; then
                hit "$entry" "$file (wildcard)"
            elif grep -q "$prefix" "$file"; then
                hit "$entry" "$file:${prefix}*"
            else
                miss "$entry" "no '$prefix*' in $file"
            fi
            ;;
        *)
            if grep -qE "(^|[^A-Za-z0-9_])${last}([^A-Za-z0-9_]|$)" "$file"; then
                hit "$entry" "$file:${last}"
            else
                miss "$entry" "no '${last}' in $file"
            fi
            ;;
    esac
}

hit() {
    hits=$((hits + 1))
    printf 'ok   %s -> %s\n' "$1" "$2"
}

miss() {
    misses=$((misses + 1))
    printf 'MISS %s -> %s\n' "$1" "$2"
}

prev_cell=""
module=""
TAB=$(printf '\t')
while IFS="$TAB" read -r cell_id token; do
    if [ "$cell_id" != "$prev_cell" ]; then
        module=""
        prev_cell=$cell_id
    fi
    token=$(printf '%s' "$token" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
    [ -n "$token" ] || continue
    old_ifs=$IFS
    IFS='/'
    set -- $token
    IFS=$old_ifs
    for part in "$@"; do
        part=$(printf '%s' "$part" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
        [ -n "$part" ] || continue
        case "$part" in
            std.*)
                rest=${part#std.}
                module=${rest%%.*}
                if [ "$rest" = "$module" ]; then
                    name=""
                else
                    name=${rest#*.}
                fi
                ;;
            *)
                if [ -z "$module" ]; then
                    miss "$part" "relative entry without a preceding std.<module>"
                    continue
                fi
                name=$part
                ;;
        esac
        check_entry "$part" "$module" "$name"
    done
done < "$tmp/entries"

echo "algorithm registry: $hits ok, $misses missing (from $REG)"
[ "$misses" -eq 0 ] || exit 1
exit 0
