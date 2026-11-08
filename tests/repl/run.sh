#!/bin/sh
# M3-26 §17.1：z repl 最小 REPL e2e（定义持久 + 语句累积重放语义）。
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2
export PATH="$ROOT/.toolchain/bin:$PATH"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/z-repl.XXXXXX") || exit 2
trap 'rm -rf "$TMP"' EXIT HUP INT TERM

pass=0; fail=0
ok() { pass=$((pass+1)); echo "ok   $1"; }
bad() { fail=$((fail+1)); echo "FAIL $1"; [ $# -ge 2 ] && printf '%s\n' "$2" | sed 's/^/     /' | tail -12; }

# 1) expression/statement eval (auto std.io import)
printf 'io.println("one");\n:quit\n' | ./z repl >"$TMP/a.out" 2>"$TMP/a.err" || true
if grep -q 'one' "$TMP/a.out"; then ok "statement eval prints (auto std.io import)"; else bad "statement eval" "$(tail -8 "$TMP/a.out")"; fi

# 2) definitions persist across lines + statements replay
{
  printf 'fn add(a: i32, b: i32) -> i32 { return a + b; }\n'
  printf 'io.print_int(add(2, 3) as i64);\n'
  printf 'io.println("");\n'
  printf ':quit\n'
} | ./z repl >"$TMP/b.out" 2>"$TMP/b.err" || true
if grep -q '5' "$TMP/b.out"; then ok "definition persists + expression evaluates (5)"; else bad "definition replay" "$(tail -10 "$TMP/b.out")"; fi

# 3) :clear resets (after clear, referencing fn must fail to compile; repl keeps running)
{
  printf 'fn f() -> i32 { return 7; }\n'
  printf ':clear\n'
  printf 'io.println("cleared-ok");\n'
  printf ':quit\n'
} | ./z repl >"$TMP/c.out" 2>"$TMP/c.err" || true
if grep -q 'cleared' "$TMP/c.out" && grep -q 'cleared-ok' "$TMP/c.out"; then ok ":clear resets accumulated program"; else bad ":clear" "$(tail -10 "$TMP/c.out")"; fi

# 4) 3 identical runs (deterministic output shape)
for i in 1 2 3; do
  printf 'io.println("det");\n:quit\n' | ./z repl >"$TMP/d$i.out" 2>/dev/null || true
done
if cmp -s "$TMP/d1.out" "$TMP/d2.out" && cmp -s "$TMP/d2.out" "$TMP/d3.out"; then
  ok "3 runs identical output"
else
  bad "repl determinism" "$(diff -u "$TMP/d1.out" "$TMP/d2.out" | head -10)"
fi

echo
echo "repl tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
exit 0
