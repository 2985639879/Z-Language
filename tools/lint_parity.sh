#!/bin/sh
# 比较 Zig `z lint` 与 Z 版统一 CLI 的真实输出。
#
# full：stdout+stderr 整份逐字节比较（包含 reference 的 parser/checker E 诊断）。
# lint：只比较 warning[L....] 三行诊断与各自的 warning bag 汇总，不比较 E 诊断、
#       最终 lint 行的 source-rules-only 后缀。负向语料可据此单独观察 linter 本身。
#
# 用法：sh tools/lint_parity.sh [--valid-only]
# 默认包含 tests/negative；已知 checker 尚未自举，因此 full/负向差异会使命令返回 1。
# --valid-only 只跑可完整对齐的 tests/cases、examples、std 与十条规则探针。
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd) || exit 2
cd "$ROOT" || exit 2
Z=${Z:-"$ROOT/zig-out/bin/z"}
VALID_ONLY=0
if [ "${1:-}" = "--valid-only" ]; then
    VALID_ONLY=1
elif [ $# -gt 0 ]; then
    echo "usage: sh tools/lint_parity.sh [--valid-only]" >&2
    exit 2
fi
if [ ! -x "$Z" ]; then
    echo "lint-parity: missing reference CLI: $Z" >&2
    exit 2
fi
TMP=$(mktemp -d "${TMPDIR:-/tmp}/z-lint-parity.$$.XXXXXX") || exit 2
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT HUP INT TERM
if ! "$Z" build selfhost/z.z -o "$TMP/zcli" >"$TMP/build.log" 2>&1; then
    echo "lint-parity: failed to build selfhost/z.z" >&2
    tail -30 "$TMP/build.log" >&2
    exit 2
fi

mkdir "$TMP/probes"
cat >"$TMP/probes/L0001.z" <<'ZEOF'
module main;
fn f() -> i32 {
    while (true) { while (true) { while (true) { while (true) { while (true) { return 1; } } } } }
    return 0;
}
ZEOF
cat >"$TMP/probes/L0002.z" <<'ZEOF'
module main;
import std.io;
fn f() -> !void {
    try {
        let a = 1;
        let b = 2;
        let c = 3;
        let d = 4;
        let e = 5;
        let f = 6;
        io.println("x");
    }
}
ZEOF
cat >"$TMP/probes/L0003.z" <<'ZEOF'
module main;
fn f() -> void {
    let unused = 1;
}
ZEOF
cat >"$TMP/probes/L0004.z" <<'ZEOF'
module main;
fn work() -> !void { return; }
fn forward() -> !void { try work(); }
ZEOF
cat >"$TMP/probes/L0005.z" <<'ZEOF'
module main;
fn work() -> !void { return; }
fn main() -> !void {
    try work();
    try work();
    try work();
}
ZEOF
cat >"$TMP/probes/L0006.z" <<'ZEOF'
module main;
error E { used
unused }
fn f() -> !void { return error.used; }
ZEOF
cat >"$TMP/probes/L0007.z" <<'ZEOF'
module main;
fn f() -> void { let password = "hunter2hunter2"; }
ZEOF
cat >"$TMP/probes/L0008.z" <<'ZEOF'
module main;
import std.io;
fn f() -> void { io.println("../etc/passwd"); }
ZEOF
if [ "$VALID_ONLY" = 0 ]; then
cat >"$TMP/probes/L0009.z" <<'ZEOF'
module main;
import std.io;
fn f(id: str) -> void { io.println("SELECT * FROM t WHERE id=" + id); }
ZEOF
fi
cat >"$TMP/probes/L0011.z" <<'ZEOF'
module main;
fn f() -> void { let tpl = "<p>{{{html}}}</p>"; }
ZEOF

filter_lint() {
    awk '/: warning\[L[0-9][0-9][0-9][0-9]\]:/ {
        print
        getline; print
        getline; print
        next
    }
    /^0 error\(s\), [0-9]+ warning\(s\)$/ { print }' "$1"
}

t_full_ok=0
t_full_bad=0
t_lint_ok=0
t_lint_bad=0

run_set() {
    name=$1
    shift
    full_ok=0
    full_bad=0
    lint_ok=0
    lint_bad=0
    for f in "$@"; do
        [ -f "$f" ] || continue
        "$Z" lint "$f" >"$TMP/ref" 2>&1
        "$TMP/zcli" lint "$f" >"$TMP/z" 2>&1
        if cmp -s "$TMP/ref" "$TMP/z"; then
            full_ok=$((full_ok + 1))
        else
            full_bad=$((full_bad + 1))
            echo "FULL-DIFF $f"
            if [ "${VERBOSE:-0}" = 1 ]; then
                diff -u "$TMP/ref" "$TMP/z" | head -50 | sed 's/^/    /'
            fi
        fi
        filter_lint "$TMP/ref" >"$TMP/ref.lint"
        filter_lint "$TMP/z" >"$TMP/z.lint"
        if cmp -s "$TMP/ref.lint" "$TMP/z.lint"; then
            lint_ok=$((lint_ok + 1))
        else
            lint_bad=$((lint_bad + 1))
            echo "LINT-DIFF $f"
            if [ "${VERBOSE:-0}" = 1 ]; then
                diff -u "$TMP/ref.lint" "$TMP/z.lint" | head -50 | sed 's/^/    /'
            fi
        fi
    done
    echo "lint-parity $name: full identical $full_ok / differs $full_bad; lint identical $lint_ok / differs $lint_bad"
    t_full_ok=$((t_full_ok + full_ok))
    t_full_bad=$((t_full_bad + full_bad))
    t_lint_ok=$((t_lint_ok + lint_ok))
    t_lint_bad=$((t_lint_bad + lint_bad))
}

run_set rules "$TMP"/probes/*.z
run_set tests/cases tests/cases/*.z
run_set examples examples/*.z
run_set std std/*.z std/algorithms/*.z
if [ "$VALID_ONLY" = 0 ]; then
    run_set tests/negative tests/negative/*.z
fi

echo "lint-parity TOTAL: full identical $t_full_ok / differs $t_full_bad; lint identical $t_lint_ok / differs $t_lint_bad"
if [ "$t_full_bad" -ne 0 ] || [ "$t_lint_bad" -ne 0 ]; then
    exit 1
fi
exit 0
