#!/bin/sh
# lint_gate.sh — CI gate for `z lint` (spec §18 / §17.1).
#
# Runs `z lint` over every std/*.z and examples/*.z file, prints a per-file
# warning count and the aggregate baseline, and fails (exit 1) if any file
# produces a lint/parse/type error. Warnings alone do not fail the gate.
#
# Usage: tools/lint_gate.sh
# Env:   Z=/path/to/z   override the CLI (default: <repo>/z)
# Exit:  0 = zero errors, 1 = at least one error, 2 = setup problem.
set -u

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT" || exit 2

Z=${Z:-"$ROOT/z"}
if [ ! -x "$Z" ]; then
    echo "lint_gate: '$Z' is not executable (build with: ./z version)" >&2
    exit 2
fi

files=$(ls std/*.z examples/*.z 2>/dev/null || true)
if [ -z "$files" ]; then
    echo "lint_gate: no std/*.z or examples/*.z files found" >&2
    exit 2
fi

count=0
errors=0
warnings=0
for f in $files; do
    count=$((count + 1))
    out=$("$Z" lint "$f" 2>&1)
    rc=$?
    w=$(printf '%s\n' "$out" | grep -cE 'warning\[L[0-9]+\]:' || true)
    warnings=$((warnings + w))
    if [ "$rc" -ne 0 ]; then
        errors=$((errors + 1))
        echo "error: z lint $f (exit $rc)"
        printf '%s\n' "$out" | grep -E 'error(\[|:)' | head -3 | sed 's/^/    /'
    elif [ "$w" -gt 0 ]; then
        echo "warn: $f: $w warning(s)"
    fi
done

echo "lint_gate: files=$count errors=$errors warnings=$warnings"
[ "$errors" -eq 0 ] || exit 1
exit 0
