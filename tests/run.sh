#!/bin/sh
# Z M1 end-to-end test runner.
#
# Usage:
#   sh tests/run.sh            run all positive/negative cases
#   sh tests/run.sh --update   rewrite tests/cases/*.expected from real runs
#
# Positive cases: tests/cases/<name>.z must exit 0 and its stdout must equal
#   tests/cases/<name>.expected byte-for-byte.
# Negative cases: tests/negative/<CODE>_<name>.z must exit nonzero and the
#   compiler output (stdout+stderr) must contain every line of the matching
#   .err file (one diagnostic-code substring per line, '#' comments allowed).
#
# Requirement: POSIX sh + POSIX base utilities only (no bashisms, no python).
# Exit status: 0 all green, 1 failures, 2 usage/toolchain error.

set -u

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd) || exit 2
cd "$ROOT" || exit 2

UPDATE=0
for arg in "$@"; do
    case "$arg" in
        --update)
            UPDATE=1
            ;;
        -h|--help)
            sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            echo "tests/run.sh: unknown argument '$arg' (use --update)" >&2
            exit 2
            ;;
    esac
done

Z=./z
if [ ! -x "$Z" ]; then
    echo "tests: ERROR: $Z not found/executable" >&2
    exit 2
fi

TMPBASE=${TMPDIR:-/tmp}
TMPDIR="$TMPBASE/z-m1-tests.$$"
rm -rf "$TMPDIR"
mkdir -p "$TMPDIR" || {
    echo "tests: ERROR: cannot create temp dir $TMPDIR" >&2
    exit 2
}
cleanup() { rm -rf "$TMPDIR"; }
trap cleanup EXIT HUP INT TERM

# ---------------------------------------------------------------------------
# 0. Toolchain smoke check: ./z must at least print its version.
# ---------------------------------------------------------------------------
if ! "$Z" version >"$TMPDIR/version.out" 2>"$TMPDIR/version.err"; then
    echo "tests: ERROR: './z version' failed; compiler is not buildable yet." >&2
    sed 's/^/  /' "$TMPDIR/version.err" >&2
    exit 2
fi
echo "== Z M1 end-to-end tests =="
sed -n '1p' "$TMPDIR/version.out" | sed 's/^/toolchain: /'

cases_total=0
cases_pass=0
cases_fail=0
cases_updated=0
neg_total=0
neg_pass=0
neg_fail=0
std_fail=0

# ---------------------------------------------------------------------------
# 1. Positive cases: stdout must match .expected exactly.
# ---------------------------------------------------------------------------
echo
echo "-- positive cases (tests/cases/*.z) --"
for src in tests/cases/*.z; do
    [ -e "$src" ] || continue
    cases_total=$((cases_total + 1))
    stem=${src%.z}
    name=$(basename "$stem")
    expected="$stem.expected"
    out="$TMPDIR/$name.out"
    err="$TMPDIR/$name.err"

    if ! "$Z" run "$src" >"$out" 2>"$err"; then
        cases_fail=$((cases_fail + 1))
        echo "FAIL $src (nonzero exit from z run)"
        sed 's/^/    /' "$err" | head -20
        continue
    fi

    if [ "$UPDATE" -eq 1 ]; then
        cp "$out" "$expected"
        cases_updated=$((cases_updated + 1))
        echo "updated $expected"
        continue
    fi

    if [ ! -f "$expected" ]; then
        cases_fail=$((cases_fail + 1))
        echo "FAIL $src (missing $expected; rerun with --update)"
        continue
    fi

    if diff -u "$expected" "$out" >"$TMPDIR/$name.diff" 2>&1; then
        cases_pass=$((cases_pass + 1))
        echo "ok   $src"
    else
        cases_fail=$((cases_fail + 1))
        echo "FAIL $src (stdout mismatch)"
        sed 's/^/    /' "$TMPDIR/$name.diff" | head -40
    fi
done

# ---------------------------------------------------------------------------
# 2. Negative cases: must fail with the expected diagnostic code(s).
# ---------------------------------------------------------------------------
echo
echo "-- negative cases (tests/negative/*.z) --"
for src in tests/negative/*.z; do
    [ -e "$src" ] || continue
    neg_total=$((neg_total + 1))
    stem=${src%.z}
    errfile="$stem.err"
    # Also accept '<name>.err' (without the leading CODE_ prefix), per task spec.
    if [ ! -f "$errfile" ]; then
        base=$(basename "$stem")
        desc=${base#*_}
        alt="$(dirname "$src")/$desc.err"
        if [ -f "$alt" ]; then
            errfile="$alt"
        fi
    fi
    out="$TMPDIR/neg-$(basename "$stem").out"

    "$Z" check "$src" >"$out" 2>&1
    rc=$?
    if [ "$rc" -eq 0 ]; then
        neg_fail=$((neg_fail + 1))
        echo "FAIL $src (expected nonzero exit, got 0)"
        continue
    fi

    if [ ! -f "$errfile" ]; then
        neg_fail=$((neg_fail + 1))
        echo "FAIL $src (missing expected-diagnostics file $errfile)"
        continue
    fi

    missing=0
    codes=""
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            ''|\#*) continue ;;
        esac
        codes="$codes $line"
        if ! grep -q -F -- "$line" "$out"; then
            missing=$((missing + 1))
            echo "FAIL $src (diagnostic '$line' not found in compiler output)"
        fi
    done <"$errfile"

    if [ "$missing" -eq 0 ]; then
        neg_pass=$((neg_pass + 1))
        echo "ok   $src (rc=$rc, codes:$codes)"
    else
        neg_fail=$((neg_fail + 1))
        sed 's/^/    /' "$out" | head -20
    fi
done

# ---------------------------------------------------------------------------
# 2.5 stdlib self-tests: `z test std` runs every #[test] fn in std/**.
# ---------------------------------------------------------------------------
echo
echo "-- stdlib self-tests (std/**) --"
if "$Z" test std >"$TMPDIR/stdtest.out" 2>&1; then
    tail -n 1 "$TMPDIR/stdtest.out" | sed 's/^/ok   z test std: /'
else
    std_fail=1
    echo "FAIL z test std"
    tail -n 40 "$TMPDIR/stdtest.out" | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
# 3. Summary
# ---------------------------------------------------------------------------
echo
echo "== summary =="
echo "positive: $cases_pass/$cases_total passed, $cases_fail failed, $cases_updated updated"
echo "negative: $neg_pass/$neg_total passed, $neg_fail failed"
if [ "$std_fail" -eq 0 ]; then
    echo "stdlib self-tests: ok"
else
    echo "stdlib self-tests: FAIL"
fi

if [ "$UPDATE" -eq 1 ]; then
    echo "note: --update mode; run without --update to verify"
    # Updating only succeeds when every source compiled and ran cleanly.
    if [ "$cases_fail" -ne 0 ] || [ "$neg_fail" -ne 0 ] || [ "$std_fail" -ne 0 ]; then
        exit 1
    fi
    exit 0
fi

if [ "$cases_fail" -ne 0 ] || [ "$neg_fail" -ne 0 ] || [ "$std_fail" -ne 0 ]; then
    echo "RESULT: FAIL"
    exit 1
fi

echo "RESULT: PASS"
exit 0
