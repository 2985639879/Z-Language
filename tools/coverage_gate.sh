#!/bin/sh
# coverage_gate.sh — M3-16 coverage threshold gate (§19.1).
#
#   bash tools/coverage_gate.sh [--min-lines PCT] [--min-functions PCT]
#
# Builds tests/coverage/cov_prog.z with --coverage, runs it with
# Z_COVERAGE_FILE, then invokes:
#   z coverage report --min-lines PCT --min-functions PCT <data>
# Data is filtered to project sources (std/ and runtime/ imported code is
# instrumented too, but a project coverage gate should measure the program
# under test, not unused stdlib functions of an imported module).
# Exit: 0 = thresholds met (PASS); 1 = build/run/report failure or below
# threshold (FAIL); 2 = setup error / no coverage data (BLOCKED).
set -u

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd) || exit 2
cd "$ROOT" || exit 2

Z=${Z:-"$ROOT/z"}
MIN_LINES=60
MIN_FUNCTIONS=60
while [ "$#" -gt 0 ]; do
    case "$1" in
        --min-lines)
            shift
            [ "$#" -gt 0 ] || { echo "coverage_gate: --min-lines requires PCT" >&2; exit 2; }
            MIN_LINES=$1
            ;;
        --min-lines=*) MIN_LINES=${1#--min-lines=} ;;
        --min-functions)
            shift
            [ "$#" -gt 0 ] || { echo "coverage_gate: --min-functions requires PCT" >&2; exit 2; }
            MIN_FUNCTIONS=$1
            ;;
        --min-functions=*) MIN_FUNCTIONS=${1#--min-functions=} ;;
        -h|--help)
            sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            echo "coverage_gate: unknown argument '$1'" >&2
            exit 2
            ;;
    esac
    shift
done

[ -x "$Z" ] || { echo "coverage_gate: '$Z' is not executable (build ./z first)" >&2; exit 2; }
command -v awk >/dev/null 2>&1 || true

TMP=$(mktemp -d "${TMPDIR:-/tmp}/zcov_gate.XXXXXX") || exit 2
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT HUP INT TERM

echo "== build cov_prog with --coverage =="
if ! "$Z" build --coverage tests/coverage/cov_prog.z -o "$TMP/cov_prog" >"$TMP/build.log" 2>&1; then
    echo "coverage_gate: FAIL (build)" >&2
    tail -15 "$TMP/build.log" >&2
    exit 1
fi
COV="$TMP/cov_prog.cov"
if ! Z_COVERAGE_FILE="$COV" "$TMP/cov_prog" >"$TMP/prog.out" 2>"$TMP/prog.err"; then
    echo "coverage_gate: FAIL (run cov_prog)" >&2
    tail -10 "$TMP/prog.err" >&2
    exit 1
fi
if [ ! -s "$COV" ]; then
    echo "coverage_gate: BLOCKED (no coverage data written to $COV)" >&2
    exit 2
fi
echo "== cov_prog output =="
cat "$TMP/prog.out"

# Project-source coverage: drop std/ and runtime/ records (they are linked into
# the instrumented binary but are not the program under test).
REPORT_DATA="$COV"
if command -v awk >/dev/null 2>&1; then
    awk -F'\t' '
        $1 ~ /^@/ { if ($2 !~ /(^|\/)std\// && $2 !~ /(^|\/)runtime\//) print }
        $1 !~ /^@/ { if ($3 !~ /(^|\/)std\// && $3 !~ /(^|\/)runtime\//) print }
    ' "$COV" > "$TMP/project.cov" || true
    if [ -s "$TMP/project.cov" ]; then
        REPORT_DATA="$TMP/project.cov"
        echo "== coverage data: project sources only (std/runtime excluded) =="
    fi
fi

echo "== coverage report (min-lines=$MIN_LINES%, min-functions=$MIN_FUNCTIONS%) =="
"$Z" coverage report --out "$TMP/coverage.info" --min-lines "$MIN_LINES" --min-functions "$MIN_FUNCTIONS" "$REPORT_DATA"
RC=$?
if [ "$RC" -eq 0 ]; then
    echo "coverage_gate: PASS (lines >= $MIN_LINES%, functions >= $MIN_FUNCTIONS%)"
else
    if [ "$RC" -eq 2 ]; then
        echo "coverage_gate: FAIL (no data / invalid threshold, exit 2)" >&2
    else
        echo "coverage_gate: FAIL (coverage below threshold, exit $RC)" >&2
    fi
fi
exit "$RC"
