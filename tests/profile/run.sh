#!/bin/sh
# M3-23 §17.1：z build --timing / --timing --json e2e。
#   * 3 次构建 exit0，stderr 含 phase 头/6 行/total；
#   * phase 顺序稳定（数值不比较）；
#   * --timing --json 的 stderr JSON 可被 python3 json 解析且含 6 个 phase 名；
#   * host hello 运行不受影响。
# CLI 未接线时 BLOCKED exit2，不伪造。
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2
export PATH="$ROOT/.toolchain/bin:$PATH"
Z="$ROOT/z"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/z-profile.XXXXXX") || exit 2
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT HUP INT TERM

pass=0; fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; [ $# -ge 2 ] && [ -n "$2" ] && printf '%s\n' "$2" | sed 's/^/     /' | tail -12; }

# 0. CLI probe
"$Z" build --timing examples/hello.z -o "$TMP/probe" >"$TMP/probe.out" 2>"$TMP/probe.err"
probe_rc=$?
if grep -q -i "unknown option\|unrecognized\|invalid option" "$TMP/probe.out" "$TMP/probe.err" 2>/dev/null; then
    echo "profile tests: BLOCKED (main.zig --timing 尚未接线)"
    tail -3 "$TMP/probe.out" "$TMP/probe.err" 2>/dev/null
    exit 2
fi
if [ "$probe_rc" -ne 0 ]; then
    bad "probe build --timing" "rc=$probe_rc
$(tail -8 "$TMP/probe.err")"
    echo "profile tests: $pass passed, $fail failed"
    exit 1
fi

phases="frontend_parse check instantiate codegen runtime_cc program_cc"
for run in 1 2 3; do
    out="$TMP/run$run"
    if "$Z" build --timing examples/hello.z -o "$out" >"$TMP/run$run.stdout" 2>"$TMP/run$run.stderr"; then
        rc=0
    else
        rc=$?
    fi
    if [ "$rc" -eq 0 ] && grep -q '^timing: phase ms$' "$TMP/run$run.stderr" &&
        grep -q '^timing: total ' "$TMP/run$run.stderr"; then
        missing=""
        order=""
        for ph in $phases; do
            if ! grep -q "^timing: $ph " "$TMP/run$run.stderr"; then missing="$missing $ph"; fi
            order="$order $(grep -o "^timing: $ph " "$TMP/run$run.stderr" | head -1 | awk '{print $2}')"
        done
        if [ -z "$missing" ]; then
            if [ "$run" -eq 1 ]; then ok "run #1: 6 phase lines + total, exit0"; fi
        else
            bad "run #$run missing phases" "$missing
$(cat "$TMP/run$run.stderr")"
        fi
    else
        bad "run #$run timing output" "rc=$rc
$(tail -8 "$TMP/run$run.stderr")"
    fi
done
# stable structure/order across 3 runs
stable=1
for run in 2 3; do
    a=$(grep '^timing: ' "$TMP/run1.stderr" | sed -E 's/ [0-9]+\.[0-9]+$//' | tr '\n' '|')
    b=$(grep '^timing: ' "$TMP/run$run.stderr" | sed -E 's/ [0-9]+\.[0-9]+$//' | tr '\n' '|')
    [ "$a" = "$b" ] || stable=0
done
[ "$stable" -eq 1 ] && ok "3x timing output structure/order stable (values vary)" || bad "3x timing stable"

# JSON mode (--timing --json)
probe_json_rc=0
"$Z" build --timing --json examples/hello.z -o "$TMP/jsonprobe" >"$TMP/json.stdout" 2>"$TMP/json.stderr" || probe_json_rc=$?
if [ "$probe_json_rc" -eq 0 ]; then
    if python3 - "$TMP/json.stderr" <<'PY'
import json, sys
raw = open(sys.argv[1], encoding='utf-8').read().strip().splitlines()
line = next((l for l in raw if l.startswith('{')), None)
if not line:
    raise SystemExit('no JSON line')
o = json.loads(line)
names = [p['name'] for p in o['phases']]
want = ['frontend_parse','check','instantiate','codegen','runtime_cc','program_cc']
assert names == want, names
assert o['total_ms'] >= 0
PY
    then
        ok "--timing --json stderr JSON parses, 6 phases in order"
    else
        bad "--timing --json parse" "$(tail -5 "$TMP/json.stderr")"
    fi
else
    bad "--timing --json run" "rc=$probe_json_rc
$(tail -8 "$TMP/json.stderr")"
fi

# host run unaffected
if "$TMP/run1" >"$TMP/hello.out" 2>&1 && grep -q "hello, Z!" "$TMP/hello.out"; then
    ok "host hello binary still runs"
else
    bad "host hello run" "$(cat "$TMP/hello.out" 2>/dev/null)"
fi

echo
echo "profile tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
exit 0
