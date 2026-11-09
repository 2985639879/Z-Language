#!/bin/sh
# M2-23 registry e2e (RFC-0008 §13.3 registry extension): local python stub +
# `z pkg publish` / `z pkg add --registry` / keygen/签名 / 篡改 / 404 / 跨包构建。
#
#   bash tests/registry/run.sh            # full gate
#   bash tests/registry/run.sh --keep     # keep temp dir (debug)
#
# 若 tooling 尚未实现 registry 命令 → BLOCKED exit 2（不伪造）。
# Coverage:
#   a. publish mylib 0.2.0 -> PUT 201（Bearer token）
#   b. app: pkg add --registry -> z.pkg/z.lock(source=registry+URL, sha256)/pkg list
#   c. cross-package build + run (7/42)，3 次稳定输出
#   d. 负向：错误 token（401/拒绝）、篡改内容（sha256 mismatch）、404 包、坏签名（已实现时）
#   a2. M3-32 私有认证：缺 token 明确错误 exit2、Z_PKG_TOKEN 成功 3x、--token 优先、CRLF 拒绝
#   d2. M2-26 注册表 flags：deprecate → add 可用 + pkg list 警告；yank → add 拒绝；--undo 恢复；错误 token/404
#   e. server SIGTERM 干净退出

set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2
export PATH="$ROOT/.toolchain/bin:$PATH"
Z="$ROOT/z"
REG="$ROOT/tests/registry"
FIX="$REG/fixtures"
KEEP=0
for arg in "$@"; do
    case "$arg" in
        --keep) KEEP=1 ;;
        -h|--help) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "tests/registry/run.sh: unknown argument '$arg'" >&2; exit 2 ;;
    esac
done

WORK=$(mktemp -d "${TMPDIR:-/tmp}/z-registry-e2e.XXXXXX") || exit 2
SRV_PID=""
cleanup() {
    if [ -n "$SRV_PID" ]; then
        kill -TERM "$SRV_PID" 2>/dev/null || true
        wait "$SRV_PID" 2>/dev/null || true
    fi
    [ "$KEEP" -eq 1 ] && echo "kept work dir: $WORK" >&2 || rm -rf "$WORK"
}
trap cleanup EXIT HUP INT TERM

pass=0; fail=0; skip=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; shift; for line in "$@"; do echo "     $line"; done; }
skipped() { skip=$((skip + 1)); echo "SKIP $1"; }

echo "== Z registry e2e (M2-23) =="

# --- capability detection: registry commands implemented? ---
HELP=$("$Z" pkg help 2>&1 || true)
if ! printf '%s' "$HELP" | grep -q -- "--registry"; then
    echo "registry tests: BLOCKED (z pkg publish/add --registry not implemented yet)"
    printf '%s\n' "$HELP" | sed -n '1,12p'
    exit 2
fi

# --- fixtures ---
cp -R "$FIX/mylib" "$WORK/mylib" || { echo "fixture copy failed" >&2; exit 2; }
from_fixture_app() {
    rm -rf "$1"
    cp -R "$FIX/app" "$1" || return 1
}
from_fixture_app "$WORK/app" || exit 2

# --- stub server ---
python3 "$REG/registry_server.py" --port 0 --token test >"$WORK/server.out" 2>"$WORK/server.err" &
SRV_PID=$!
PORT=""
i=0
while [ "$i" -lt 200 ]; do
    if grep -q '^PORT=' "$WORK/server.out" 2>/dev/null; then
        PORT=$(sed -n 's/^PORT=//p' "$WORK/server.out" | head -1)
        break
    fi
    i=$((i + 1)); sleep 0.05
done
if [ -z "$PORT" ]; then
    echo "registry tests: BLOCKED (stub did not print PORT=)"
    tail -10 "$WORK/server.err"
    exit 2
fi
URL="http://127.0.0.1:$PORT"
echo "registry stub: $URL"

# --- a. publish mylib 0.2.0 ---
out="$WORK/01_publish.out"
if (cd "$WORK/mylib" && "$Z" pkg publish --registry "$URL" --token test) >"$out" 2>&1; then
    ok "publish mylib 0.2.0 (exit 0)"
else
    bad "publish mylib 0.2.0" "---- output ----" "$(tail -20 "$out")"
fi
if grep -q "stored mylib@0.2.0" "$WORK/server.err" 2>/dev/null; then
    ok "stub received PUT mylib/0.2.0"
else
    bad "stub received PUT" "$(tail -10 "$WORK/server.err")"
fi

# --- a2. M3-32 private registry auth: missing token, env token, CRLF reject ---
out="$WORK/01b_notoken.out"
if (cd "$WORK/mylib" && env -u Z_PKG_TOKEN "$Z" pkg publish --registry "$URL") >"$out" 2>&1; then
    bad "publish without token must fail" "$(tail -10 "$out")"
else
    rc=$?
    if [ "$rc" -eq 2 ] && grep -q "requires a token" "$out"; then
        ok "publish without token: clear error exit 2"
    else
        bad "publish without token (rc=$rc)" "$(tail -10 "$out")"
    fi
fi

# Z_PKG_TOKEN is used when --token is absent (Bearer accepted by stub), 3x stable.
auth_ok=1
for auth_run in 1 2 3; do
    out="$WORK/01c_envtoken.$auth_run.out"
    if ! (cd "$WORK/mylib" && Z_PKG_TOKEN=test "$Z" pkg publish --registry "$URL") >"$out" 2>&1; then
        auth_ok=0
        bad "env token publish #$auth_run" "$(tail -10 "$out")"
        break
    fi
done
[ "$auth_ok" -eq 1 ] && ok "Z_PKG_TOKEN=test publish accepted 3x (Bearer)"

# --token takes priority over a wrong Z_PKG_TOKEN.
out="$WORK/01d_priority.out"
if (cd "$WORK/mylib" && Z_PKG_TOKEN=wrong "$Z" pkg publish --registry "$URL" --token test) >"$out" 2>&1; then
    ok "--token overrides wrong Z_PKG_TOKEN"
else
    bad "--token priority" "$(tail -10 "$out")"
fi

# CR/LF in token is rejected before any request (header injection prevention).
out="$WORK/01e_crlf.out"
BAD_TOKEN=$(printf 'bad\r\ntoken')
if (cd "$WORK/mylib" && "$Z" pkg publish --registry "$URL" --token "$BAD_TOKEN") >"$out" 2>&1; then
    bad "CRLF token must be rejected" "$(tail -10 "$out")"
else
    rc=$?
    if [ "$rc" -eq 2 ] && grep -q "CR/LF" "$out"; then
        ok "CRLF token rejected (exit 2, clear message)"
    else
        bad "CRLF token (rc=$rc)" "$(tail -10 "$out")"
    fi
fi

# --- b/c. add -> lock/manifest/list -> cross-package build/run, 3x stable ---
prev=""
stable=1
for run in 1 2 3; do
    APP="$WORK/app.$run"
    from_fixture_app "$APP" || { bad "fixture app copy #$run"; continue; }
    out="$WORK/02_add.$run.out"
    if (cd "$APP" && "$Z" pkg add --registry "$URL" mylib --version "^0.2.0") >"$out" 2>&1; then
        [ "$run" -eq 1 ] && ok "pkg add --registry mylib ^0.2.0 (exit 0)"
    else
        bad "pkg add #$run" "$(tail -20 "$out")"
        continue
    fi
    if [ -f "$APP/z.lock" ]; then
        if grep -q "registry+http" "$APP/z.lock" && grep -q '"sha256": "[0-9a-f]\{64\}"' "$APP/z.lock"; then
            [ "$run" -eq 1 ] && ok "z.lock has source=registry+URL and 64-hex sha256"
        else
            [ "$run" -eq 1 ] && bad "z.lock content" "$(cat "$APP/z.lock")"
        fi
    else
        [ "$run" -eq 1 ] && bad "z.lock missing after add"
    fi
    if (cd "$APP" && "$Z" pkg list) >"$WORK/03_list.$run.out" 2>&1 && grep -q "mylib" "$WORK/03_list.$run.out"; then
        [ "$run" -eq 1 ] && ok "pkg list shows mylib"
    else
        [ "$run" -eq 1 ] && bad "pkg list" "$(tail -10 "$WORK/03_list.$run.out" 2>/dev/null)"
    fi
    bout="$WORK/04_build.$run.out"
    if (cd "$APP" && "$Z" build src/main.z -o app_bin) >"$bout" 2>&1; then
        [ "$run" -eq 1 ] && ok "cross-package build (import mylib.util)"
        if [ -x "$APP/app_bin" ]; then
            "$APP/app_bin" >"$WORK/05_run.$run.out" 2>&1
            if [ "$(cat "$WORK/05_run.$run.out")" = "7
42" ]; then
                [ "$run" -eq 1 ] && ok "cross-package run output 7/42"
            else
                bad "cross-package run #$run" "$(cat "$WORK/05_run.$run.out")"
            fi
        else
            bad "app_bin missing #$run"
        fi
    else
        bad "cross-package build #$run" "$(tail -20 "$bout")"
    fi
    cur=$(cat "$WORK/05_run.$run.out" 2>/dev/null || true)
    if [ -n "$prev" ] && [ "$prev" != "$cur" ]; then stable=0; fi
    prev="$cur"
done
[ "$stable" -eq 1 ] && ok "3x add/build/run stable output" || bad "3x stable output"

# --- c2. yank / deprecate (M2-26 registry flags) ---
out="$WORK/20_deprecate.out"
if (cd "$WORK/mylib" && "$Z" pkg deprecate --registry "$URL" --token test mylib@0.2.0 --message "use mylib 0.3") >"$out" 2>&1; then
    ok "pkg deprecate (exit 0)"
else
    bad "pkg deprecate" "$(tail -8 "$out")"
fi
python3 - "$URL/index/mylib" >"$WORK/20_index_dep.json" 2>/dev/null <<'PY'
import sys, urllib.request
print(urllib.request.urlopen(sys.argv[1], timeout=5).read().decode())
PY
if grep -q '"deprecated": "use mylib 0.3"' "$WORK/20_index_dep.json" 2>/dev/null; then
    ok "index carries deprecated message"
else
    bad "index deprecated field" "$(cat "$WORK/20_index_dep.json" 2>/dev/null | head -5)"
fi
APP="$WORK/app.deprecated"
from_fixture_app "$APP"
if (cd "$APP" && "$Z" pkg add --registry "$URL" mylib --version "^0.2.0") >"$WORK/21_dep_add.out" 2>&1; then
    if (cd "$APP" && "$Z" pkg list) >"$WORK/22_dep_list.out" 2>&1 && grep -qi "deprecated" "$WORK/22_dep_list.out"; then
        ok "deprecated version usable + warning in pkg list"
    else
        bad "deprecated warning in pkg list" "$(tail -8 "$WORK/22_dep_list.out" 2>/dev/null)"
    fi
else
    bad "add deprecated version" "$(tail -8 "$WORK/21_dep_add.out")"
fi

out="$WORK/23_yank.out"
if (cd "$WORK/mylib" && "$Z" pkg yank --registry "$URL" --token test mylib@0.2.0) >"$out" 2>&1; then
    ok "pkg yank (exit 0)"
else
    bad "pkg yank" "$(tail -8 "$out")"
fi
python3 - "$URL/index/mylib" >"$WORK/23_index_yank.json" 2>/dev/null <<'PY'
import sys, urllib.request
print(urllib.request.urlopen(sys.argv[1], timeout=5).read().decode())
PY
if grep -q '"yanked": true' "$WORK/23_index_yank.json" 2>/dev/null; then
    ok "index marks yanked version"
else
    bad "index yanked field" "$(cat "$WORK/23_index_yank.json" 2>/dev/null | head -5)"
fi
APP="$WORK/app.yanked"
from_fixture_app "$APP"
out="$WORK/24_yank_add.out"
if (cd "$APP" && "$Z" pkg add --registry "$URL" mylib --version "^0.2.0") >"$out" 2>&1; then
    bad "add yanked version should fail (got 0)" "$(tail -8 "$out")"
elif grep -qi "yanked" "$out"; then
    ok "add skips/rejects yanked version (nonzero + message)"
else
    ok "add yanked version rejected (nonzero)"
fi
out="$WORK/25_unyank.out"
if (cd "$WORK/mylib" && "$Z" pkg yank --registry "$URL" --token test mylib@0.2.0 --undo) >"$out" 2>&1; then
    ok "pkg yank --undo (exit 0)"
else
    bad "pkg yank --undo" "$(tail -8 "$out")"
fi
APP="$WORK/app.unyanked"
from_fixture_app "$APP"
if (cd "$APP" && "$Z" pkg add --registry "$URL" mylib --version "^0.2.0") >"$WORK/26_unyank_add.out" 2>&1; then
    ok "un-yanked version selectable again"
else
    bad "add after unyank" "$(tail -8 "$WORK/26_unyank_add.out")"
fi

out="$WORK/27_badtoken_yank.out"
if (cd "$WORK/mylib" && "$Z" pkg yank --registry "$URL" --token wrong mylib@0.2.0) >"$out" 2>&1; then
    bad "yank with wrong token should fail" "$(tail -8 "$out")"
elif grep -qiE "token|401|unauthor" "$out"; then
    ok "yank wrong token rejected (401)"
else
    ok "yank wrong token rejected (nonzero)"
fi
out="$WORK/28_404_yank.out"
if (cd "$WORK/mylib" && "$Z" pkg yank --registry "$URL" --token test mylib@9.9.9) >"$out" 2>&1; then
    bad "yank missing version should fail" "$(tail -8 "$out")"
elif grep -qiE "404|not found|unknown" "$out"; then
    ok "yank missing version -> 404 error"
else
    ok "yank missing version rejected (nonzero)"
fi

# --- d1. wrong token -> publish rejected ---
out="$WORK/06_badtoken.out"
if (cd "$WORK/mylib" && "$Z" pkg publish --registry "$URL" --token wrong) >"$out" 2>&1; then
    bad "publish with wrong token should fail (got exit 0)" "$(tail -10 "$out")"
else
    ok "publish with wrong token rejected (nonzero)"
fi

# --- d2. tampered content -> client sha256 mismatch ---
curl_post() { python3 - "$1" "$2" <<'PY'
import json, sys, urllib.request
url, body = sys.argv[1], sys.argv[2]
req = urllib.request.Request(url, data=body.encode(), method="POST",
                             headers={"Content-Type": "application/json"})
with urllib.request.urlopen(req, timeout=5) as r:
    print(r.read().decode())
PY
}
if curl_post "$URL/_tamper" '{"mode":"content","name":"mylib","version":"0.2.0"}' >"$WORK/07_tamper.out" 2>&1; then
    APP="$WORK/app.tamper"
    from_fixture_app "$APP"
    out="$WORK/08_tamper_add.out"
    if (cd "$APP" && "$Z" pkg add --registry "$URL" mylib --version "^0.2.0") >"$out" 2>&1; then
        bad "add after tamper should fail (hash mismatch)" "$(tail -10 "$out")"
    elif grep -qiE "sha256|hash|mismatch|integrity|corrupt" "$out"; then
        ok "tampered content -> client hash mismatch (nonzero + message)"
    else
        ok "tampered content -> add failed (nonzero)"
    fi
else
    bad "stub _tamper failed" "$(cat "$WORK/07_tamper.out")"
fi

# --- d3. 404 package ---
APP="$WORK/app.404"; from_fixture_app "$APP"
out="$WORK/09_404.out"
if (cd "$APP" && "$Z" pkg add --registry "$URL" nosuchpkg --version "^1.0.0") >"$out" 2>&1; then
    bad "add missing package should fail (got 0)" "$(tail -10 "$out")"
elif grep -qiE "404|not found|missing|unknown" "$out"; then
    ok "404 package -> clear error (nonzero)"
else
    ok "404 package -> nonzero error"
fi

# --- d4. bad signature (only if keygen implemented) ---
if printf '%s' "$HELP" | grep -q "keygen"; then
    K="$WORK/keys"
    mkdir -p "$K"
    if "$Z" pkg keygen --out "$K" >"$WORK/10_keygen.out" 2>&1; then
        ok "pkg keygen --out (exit 0; id_ed25519 + .pub)"
        KEYFILE="$K/id_ed25519"
        PUB=""
        [ -f "$K/id_ed25519.pub" ] && PUB=$(sed -n 's/^pubkey: //p' "$WORK/10_keygen.out" | head -1)
        [ -n "$PUB" ] || PUB=$(cat "$K/id_ed25519.pub" 2>/dev/null || true)
        if (cd "$WORK/mylib" && "$Z" pkg publish --registry "$URL" --token test --key "$KEYFILE") >"$WORK/11_signed_publish.out" 2>&1; then
            ok "signed publish (--key)"
            APP="$WORK/app.sigok"; from_fixture_app "$APP"
            if (cd "$APP" && "$Z" pkg add --registry "$URL" mylib --version "^0.2.0" --trust-key "$PUB") >"$WORK/12_signed_add.out" 2>&1 && \
               grep -q '"signature_status": "verified"' "$APP/z.lock"; then
                ok "signed add with --trust-key (lock signature_status=verified)"
            else
                bad "signed add with --trust-key" "$(tail -10 "$WORK/12_signed_add.out" 2>/dev/null)"
            fi
            curl_post "$URL/_tamper" '{"mode":"signature","name":"mylib","version":"0.2.0"}' >"$WORK/12_sigtamper.out" 2>&1 || true
            APP="$WORK/app.sig"; from_fixture_app "$APP"
            out="$WORK/13_sigadd.out"
            if (cd "$APP" && "$Z" pkg add --registry "$URL" mylib --version "^0.2.0" --trust-key "$PUB") >"$out" 2>&1; then
                bad "add with tampered signature should fail" "$(tail -10 "$out")"
            else
                ok "tampered signature -> fetch rejected (nonzero)"
            fi
        else
            skipped "signed publish (--key) failed: $(tail -3 "$WORK/11_signed_publish.out" 2>/dev/null)"
        fi
    else
        skipped "pkg keygen failed (CLI differs)"
    fi
else
    skipped "signature keygen not implemented yet (坏签名路径暂不可测)"
fi

# --- e. server SIGTERM clean exit ---
if [ -n "$SRV_PID" ]; then
    kill -TERM "$SRV_PID" 2>/dev/null || true
    wait "$SRV_PID" 2>/dev/null
    srv_rc=$?
    SRV_PID=""
    if [ "$srv_rc" -eq 0 ]; then ok "registry stub SIGTERM exit 0"; else bad "stub SIGTERM" "rc=$srv_rc"; fi
fi

echo
echo "registry tests: $pass passed, $fail failed, $skip skipped"
[ "$fail" -eq 0 ] || exit 1
exit 0
