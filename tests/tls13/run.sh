#!/bin/sh
# M3-48：TLS 1.3 客户端 ↔ openssl s_server 真实互操作（§18.2）。
#
#   sh tests/tls13/run.sh
#
# 生成一次性 ECDSA P-256 自签证书 → 启动 `openssl s_server -tls1_3 -www` →
# 用 Z 客户端完成握手 + 发送 HTTP/1.0 GET + 解密响应，断言 `HTTP/1.0 200`。
# 同时验证：非 TLS 端点的握手被拒绝（协议错误退出）。
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2
Z="$ROOT/z"
if ! command -v openssl >/dev/null 2>&1; then
    echo "tls13 tests: BLOCKED (openssl not found; refusing to fake results)"
    exit 2
fi
TMP=$(mktemp -d "${TMPDIR:-/tmp}/z-tls13.XXXXXX") || exit 2
cleanup() {
    [ -n "${SRV_PID:-}" ] && kill "$SRV_PID" 2>/dev/null
    [ -n "${SRV2_PID:-}" ] && kill "$SRV2_PID" 2>/dev/null
    [ -n "${SRV3_PID:-}" ] && kill "$SRV3_PID" 2>/dev/null
    [ -n "${SRV4_PID:-}" ] && kill "$SRV4_PID" 2>/dev/null
    [ -n "${SRV5_PID:-}" ] && kill "$SRV5_PID" 2>/dev/null
    [ -n "${SRV6_PID:-}" ] && kill "$SRV6_PID" 2>/dev/null
    [ -n "${SRV7_PID:-}" ] && kill "$SRV7_PID" 2>/dev/null
    [ -n "${SRV8_PID:-}" ] && # HTTPS 便捷 API：std.http_client.https_get_with_trust（独立服务器实例）
PORT9=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
openssl s_server -accept "$PORT9" -cert "$TMP/eku_srv.pem" -key "$TMP/eku.key" -tls1_3 -www -quiet \
    >"$TMP/srv9.log" 2>&1 </dev/null &
SRV9_PID=$!
i=0
while [ $i -lt 40 ]; do
    if python3 - "$PORT9" <<'PY' >/dev/null 2>&1
import socket, sys
s = socket.socket(); s.settimeout(0.3)
try:
    s.connect(("127.0.0.1", int(sys.argv[1])))
except Exception:
    raise SystemExit(1)
finally:
    s.close()
PY
    then break; fi
    i=$((i+1)); sleep 0.2
done
if "$Z" build tests/tls13/https_get.z -o "$TMP/httpsget" >"$TMP/httpsget.log" 2>&1; then
    "$TMP/httpsget" "$PORT9" "$TMP/rca.pem" >"$TMP/https.out" 2>&1
    hg_rc=$?
    if [ "$hg_rc" -eq 0 ] && grep -q 'status_line=HTTP/1.0 200' "$TMP/https.out"; then
        ok "https_get_with_trust returns HTTP/1.0 200 through std.http_client"
    else
        bad "https_get_with_trust" "rc=$hg_rc $(head -6 "$TMP/https.out")"
    fi
else
    bad "build https_get" "$(tail -5 "$TMP/httpsget.log")"
fi
kill "$SRV9_PID" 2>/dev/null
kill "$SRV8_PID" 2>/dev/null
    rm -rf "$TMP"
}
trap cleanup EXIT HUP INT TERM

pass=0; fail=0
ok() { pass=$((pass+1)); echo "ok   $1"; }
bad() { fail=$((fail+1)); echo "FAIL $1"; shift; [ $# -ge 1 ] && printf '%s\n' "$*" | sed 's/^/     /' | tail -12; }

# 构建客户端
if ! "$Z" build tests/tls13/client.z -o "$TMP/tlsclient" >"$TMP/build.log" 2>&1; then
    bad "build tls13 client" "$(cat "$TMP/build.log")"
    echo; echo "tls13 tests: $pass passed, $fail failed"; exit 1
fi
ok "build tls13 client"

# 生成证书：SAN=localhost（主机名匹配）与 SAN=example.test（故意不匹配，用于负向断言）
openssl ecparam -name prime256v1 -genkey -noout -out "$TMP/k.pem" 2>/dev/null || bad "ecparam"
openssl req -new -x509 -key "$TMP/k.pem" -subj "/CN=localhost" -days 2 \
    -addext "subjectAltName=DNS:localhost" -out "$TMP/c.pem" 2>/dev/null || bad "self-signed cert (localhost)"
openssl ecparam -name prime256v1 -genkey -noout -out "$TMP/k2.pem" 2>/dev/null || bad "ecparam2"
openssl req -new -x509 -key "$TMP/k2.pem" -subj "/CN=example.test" -days 2 \
    -addext "subjectAltName=DNS:example.test" -out "$TMP/c2.pem" 2>/dev/null || bad "self-signed cert (example.test)"

# 找一个空闲端口
PORT=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
[ -n "$PORT" ] || { bad "pick port"; PORT=18443; }

# 启动 s_server（TLS 1.3 only）
openssl s_server -accept "$PORT" -cert "$TMP/c.pem" -key "$TMP/k.pem" -tls1_3 -www -alpn http/1.1 -quiet >"$TMP/srv.log" 2>&1 </dev/null &
SRV_PID=$!
i=0
while [ $i -lt 40 ]; do
    if python3 - "$PORT" <<'PY' >/dev/null 2>&1
import socket, sys
s = socket.socket()
s.settimeout(0.3)
try:
    s.connect(("127.0.0.1", int(sys.argv[1])))
    print("up")
except Exception:
    raise SystemExit(1)
finally:
    s.close()
PY
    then break; fi
    i=$((i+1)); sleep 0.2
done

# 1) 三次握手 + HTTP GET（AES-128-GCM 与 ChaCha 各一由服务器决定，这里断言成功即可）
run_ok=0
for it in 1 2 3; do
    if "$TMP/tlsclient" "$PORT" >"$TMP/c$it.out" 2>"$TMP/c$it.err"; then
        if grep -q '^http_ok=HTTP/1.0 200' "$TMP/c$it.out" \
            && grep -q '^cipher=4865$\|^cipher=4867$' "$TMP/c$it.out" \
            && grep -q '^cert_seen=1$' "$TMP/c$it.out" \
            && grep -q '^cert_host=1$' "$TMP/c$it.out" \
            && grep -q '^cert_time=1$' "$TMP/c$it.out" \
            && grep -q '^cert_eku=1$' "$TMP/c$it.out" \
            && grep -q '^alpn=http/1.1$' "$TMP/c$it.out" \
            && grep -q '^cert_verify=1$' "$TMP/c$it.out"; then
            run_ok=$((run_ok+1))
        fi
    fi
done
if [ "$run_ok" -eq 3 ]; then
    ok "3x TLS 1.3 handshake + HTTP/1.0 200 + SAN/validity + CertificateVerify(ECDSA P-256) + ALPN (cipher=$(sed -n 's/^cipher=//p' "$TMP/c1.out"))"
else
    bad "TLS 1.3 handshake/HTTP" "$(cat "$TMP/c1.out" "$TMP/c1.err" 2>/dev/null | head -20)"
fi

# 2) 输出稳定性（3 次首行一致）
if [ -f "$TMP/c1.out" ] && cmp -s "$TMP/c1.out" "$TMP/c2.out" && cmp -s "$TMP/c2.out" "$TMP/c3.out"; then
    ok "3x identical client output"
else
    bad "client output stability" "$(diff -u "$TMP/c1.out" "$TMP/c2.out" 2>/dev/null | head -10)"
fi

# 3) 证书主机名不匹配必须被识别（cert_host=0，但握手仍完成——签名校验仍缺，见 RFC-0063）
PORT2=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
openssl s_server -accept "$PORT2" -cert "$TMP/c2.pem" -key "$TMP/k2.pem" -tls1_3 -www -quiet >"$TMP/srv2.log" 2>&1 </dev/null &
SRV2_PID=$!
i=0
while [ $i -lt 40 ]; do
    if python3 - "$PORT2" <<'PY' >/dev/null 2>&1
import socket, sys
s = socket.socket(); s.settimeout(0.3)
try:
    s.connect(("127.0.0.1", int(sys.argv[1])))
except Exception:
    raise SystemExit(1)
finally:
    s.close()
PY
    then break; fi
    i=$((i+1)); sleep 0.2
done
"$TMP/tlsclient" "$PORT2" >"$TMP/mismatch.out" 2>&1
mm_rc=$?
if [ "$mm_rc" -eq 0 ] && grep -q '^cert_host=0$' "$TMP/mismatch.out" && grep -q '^cert_seen=1$' "$TMP/mismatch.out"; then
    ok "certificate hostname mismatch detected (cert_host=0, handshake still completes)"
else
    bad "certificate hostname mismatch" "rc=$mm_rc $(head -8 "$TMP/mismatch.out")"
fi
# 严格模式：同一台「证书主机名不匹配」的服务器必须被拒绝（exit 1）
"$TMP/tlsclient" "$PORT2" localhost strict >"$TMP/strict.out" 2>&1
st_rc=$?
if [ "$st_rc" -eq 1 ] && grep -q '^fail=5$' "$TMP/strict.out"; then
    ok "strict mode rejects hostname-mismatched certificate (exit 1, fail=5)"
else
    bad "strict mode mismatch rejection" "rc=$st_rc $(head -8 "$TMP/strict.out")"
fi

# 严格模式：匹配的服务器必须通过
"$TMP/tlsclient" "$PORT" localhost strict >"$TMP/strictok.out" 2>&1
sok_rc=$?
if [ "$sok_rc" -eq 0 ] && grep -q '^http_ok=HTTP/1.0 200' "$TMP/strictok.out"; then
    ok "strict mode accepts matching certificate"
else
    bad "strict mode accept" "rc=$sok_rc $(head -8 "$TMP/strictok.out")"
fi
kill "$SRV2_PID" 2>/dev/null

# 4) 服务器不支持 ALPN 时，协商结果为空且握手仍成功（RFC 7301：提案可被忽略）
PORT3=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
openssl s_server -accept "$PORT3" -cert "$TMP/c.pem" -key "$TMP/k.pem" -tls1_3 -www -quiet >"$TMP/srv3.log" 2>&1 </dev/null &
SRV3_PID=$!
i=0
while [ $i -lt 40 ]; do
    if python3 - "$PORT3" <<'PY' >/dev/null 2>&1
import socket, sys
s = socket.socket(); s.settimeout(0.3)
try:
    s.connect(("127.0.0.1", int(sys.argv[1])))
except Exception:
    raise SystemExit(1)
finally:
    s.close()
PY
    then break; fi
    i=$((i+1)); sleep 0.2
done
"$TMP/tlsclient" "$PORT3" localhost >"$TMP/noalpn.out" 2>&1
na_rc=$?
if [ "$na_rc" -eq 0 ] && grep -q '^alpn=$' "$TMP/noalpn.out" && grep -q '^http_ok=HTTP/1.0 200' "$TMP/noalpn.out"; then
    ok "server without ALPN -> alpn empty, handshake still succeeds"
else
    bad "no-ALPN server" "rc=$na_rc $(head -8 "$TMP/noalpn.out")"
fi
kill "$SRV3_PID" 2>/dev/null

# 5) 证书链验证（信任锚）：CA 签发叶证书 → 正确锚通过、错误锚被拒
openssl ecparam -name prime256v1 -genkey -noout -out "$TMP/ca.key" 2>/dev/null
openssl req -new -x509 -key "$TMP/ca.key" -subj "/CN=Z Test CA" -days 5 -out "$TMP/ca.pem" 2>/dev/null
openssl ecparam -name prime256v1 -genkey -noout -out "$TMP/lf.key" 2>/dev/null
openssl req -new -key "$TMP/lf.key" -subj "/CN=localhost" -out "$TMP/lf.csr" 2>/dev/null
openssl x509 -req -in "$TMP/lf.csr" -CA "$TMP/ca.pem" -CAkey "$TMP/ca.key" -CAcreateserial \
    -days 3 -out "$TMP/lf.pem" -extfile <(printf "subjectAltName=DNS:localhost\n") 2>/dev/null
openssl x509 -in "$TMP/ca.pem" -outform DER -out "$TMP/ca.der" 2>/dev/null
openssl x509 -in "$TMP/lf.pem" -outform DER -out "$TMP/lf.der" 2>/dev/null
PORT4=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
openssl s_server -accept "$PORT4" -cert "$TMP/lf.pem" -key "$TMP/lf.key" -tls1_3 -www -quiet >"$TMP/srv4.log" 2>&1 </dev/null &
SRV4_PID=$!
i=0
while [ $i -lt 40 ]; do
    if python3 - "$PORT4" <<'PY' >/dev/null 2>&1
import socket, sys
s = socket.socket(); s.settimeout(0.3)
try:
    s.connect(("127.0.0.1", int(sys.argv[1])))
except Exception:
    raise SystemExit(1)
finally:
    s.close()
PY
    then break; fi
    i=$((i+1)); sleep 0.2
done
"$TMP/tlsclient" "$PORT4" localhost strict "$TMP/ca.der" >"$TMP/chain_ok.out" 2>&1
ch_rc=$?
if [ "$ch_rc" -eq 0 ] && grep -q '^cert_chain=1$' "$TMP/chain_ok.out" && grep -q '^cert_verify=1$' "$TMP/chain_ok.out" \
    && grep -q '^http_ok=HTTP/1.0 200' "$TMP/chain_ok.out"; then
    ok "chain verification with pinned CA anchor (cert_chain=1, cert_verify=1, HTTP 200)"
else
    bad "chain verification (pinned CA)" "rc=$ch_rc $(head -10 "$TMP/chain_ok.out")"
fi
"$TMP/tlsclient" "$PORT4" localhost strict "$TMP/lf.der" >"$TMP/chain_bad.out" 2>&1
cb_rc=$?
if [ "$cb_rc" -eq 1 ] && grep -q '^fail=5$' "$TMP/chain_bad.out"; then
    ok "wrong trust anchor rejected (exit 1, fail=5)"
else
    bad "wrong trust anchor" "rc=$cb_rc $(head -6 "$TMP/chain_bad.out")"
fi
kill "$SRV4_PID" 2>/dev/null

# 6) 多级链（leaf ← intermediate ← root）：只钉根证书，服务器用 -cert_chain 提供中间证书
openssl ecparam -name prime256v1 -genkey -noout -out "$TMP/rt.key" 2>/dev/null
openssl req -new -x509 -key "$TMP/rt.key" -subj "/CN=Z Root CA" -days 5 -out "$TMP/rt.pem" 2>/dev/null
openssl ecparam -name prime256v1 -genkey -noout -out "$TMP/im.key" 2>/dev/null
openssl req -new -key "$TMP/im.key" -subj "/CN=Z Intermediate CA" -out "$TMP/im.csr" 2>/dev/null
printf "basicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\n" > "$TMP/ext.cnf"
openssl x509 -req -in "$TMP/im.csr" -CA "$TMP/rt.pem" -CAkey "$TMP/rt.key" -CAcreateserial \
    -days 4 -extfile "$TMP/ext.cnf" -out "$TMP/im.pem" 2>/dev/null
openssl ecparam -name prime256v1 -genkey -noout -out "$TMP/lt.key" 2>/dev/null
openssl req -new -key "$TMP/lt.key" -subj "/CN=localhost" -out "$TMP/lt.csr" 2>/dev/null
openssl x509 -req -in "$TMP/lt.csr" -CA "$TMP/im.pem" -CAkey "$TMP/im.key" -CAcreateserial \
    -days 3 -out "$TMP/lt.pem" -extfile <(printf "subjectAltName=DNS:localhost\n") 2>/dev/null
PORT5=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
openssl s_server -accept "$PORT5" -cert "$TMP/lt.pem" -key "$TMP/lt.key" -cert_chain "$TMP/im.pem" \
    -tls1_3 -www -quiet >"$TMP/srv5.log" 2>&1 </dev/null &
SRV5_PID=$!
i=0
while [ $i -lt 40 ]; do
    if python3 - "$PORT5" <<'PY' >/dev/null 2>&1
import socket, sys
s = socket.socket(); s.settimeout(0.3)
try:
    s.connect(("127.0.0.1", int(sys.argv[1])))
except Exception:
    raise SystemExit(1)
finally:
    s.close()
PY
    then break; fi
    i=$((i+1)); sleep 0.2
done
"$TMP/tlsclient" "$PORT5" localhost strict "$TMP/rt.pem" >"$TMP/path_ok.out" 2>&1
pt_rc=$?
if [ "$pt_rc" -eq 0 ] && grep -q '^cert_chain=1$' "$TMP/path_ok.out" && grep -q '^http_ok=HTTP/1.0 200' "$TMP/path_ok.out"; then
    ok "3-level chain via PEM root anchor (leaf<-intermediate<-root, cert_chain=1, HTTP 200)"
else
    bad "3-level chain" "rc=$pt_rc $(head -10 "$TMP/path_ok.out")"
fi
"$TMP/tlsclient" "$PORT5" localhost strict "$TMP/lt.pem" >"$TMP/path_bad.out" 2>&1
pb_rc=$?
if [ "$pb_rc" -eq 1 ] && grep -q '^fail=5$' "$TMP/path_bad.out"; then
    ok "pinning the leaf instead of the root is rejected (exit 1, fail=5)"
else
    bad "pin leaf rejection" "rc=$pb_rc $(head -8 "$TMP/path_bad.out")"
fi
kill "$SRV5_PID" 2>/dev/null

# 7) PEM bundle 解析（真实多证书 PEM）+ 系统 bundle（若存在）
if "$Z" build tests/tls13/pem_bundle.z -o "$TMP/pemb" >"$TMP/pemb.log" 2>&1; then
    cat "$TMP/rt.pem" "$TMP/im.pem" > "$TMP/bundle.pem"
    "$TMP/pemb" "$TMP/bundle.pem" >"$TMP/pemb.out" 2>&1
    if grep -q '^count=2 first_ok=1$' "$TMP/pemb.out"; then
        ok "PEM bundle with 2 certificates decoded (count=2, first parseable)"
    else
        bad "PEM bundle decode" "$(head -5 "$TMP/pemb.out")"
    fi
    SYS=/etc/ssl/certs/ca-certificates.crt
    if [ -f "$SYS" ]; then
        "$TMP/pemb" "$SYS" >"$TMP/pemb_sys.out" 2>&1
        n=$(sed -n 's/^count=\([0-9]*\) first_ok=1$/\1/p' "$TMP/pemb_sys.out")
        if [ -n "$n" ] && [ "$n" -ge 50 ]; then
            ok "system CA bundle decoded ($n certificates, first parseable)"
        else
            bad "system CA bundle" "$(head -5 "$TMP/pemb_sys.out")"
        fi
    else
        ok "system CA bundle absent -> skipped (no fabrication)"
    fi
else
    bad "build pem_bundle" "$(tail -5 "$TMP/pemb.log")"
fi

# 8) RSA 签发链：RSA CA 签 ECDSA 叶证书（sha256WithRSAEncryption）→ 只钉 RSA 根即可通过
openssl genrsa -out "$TMP/rca.key" 2048 2>/dev/null
openssl req -new -x509 -key "$TMP/rca.key" -subj "/CN=Z RSA Root CA" -days 5 \
    -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -out "$TMP/rca.pem" 2>/dev/null
openssl ecparam -name prime256v1 -genkey -noout -out "$TMP/re.key" 2>/dev/null
openssl req -new -key "$TMP/re.key" -subj "/CN=localhost" -out "$TMP/re.csr" 2>/dev/null
openssl x509 -req -in "$TMP/re.csr" -CA "$TMP/rca.pem" -CAkey "$TMP/rca.key" -CAcreateserial \
    -days 3 -out "$TMP/re.pem" -extfile <(printf "subjectAltName=DNS:localhost\n") 2>/dev/null
# RSA 叶证书（同一 RSA 根签发），用于「全 RSA 路径」用例
openssl genrsa -out "$TMP/leaf_rsa.key" 2048 2>/dev/null
openssl req -new -key "$TMP/leaf_rsa.key" -subj "/CN=localhost" -out "$TMP/leaf_rsa.csr" 2>/dev/null
openssl x509 -req -in "$TMP/leaf_rsa.csr" -CA "$TMP/rca.pem" -CAkey "$TMP/rca.key" -CAcreateserial \
    -days 3 -out "$TMP/leaf_rsa.pem" -extfile <(printf "subjectAltName=DNS:localhost\n") 2>/dev/null
PORT6=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
openssl s_server -accept "$PORT6" -cert "$TMP/re.pem" -key "$TMP/re.key" -tls1_3 -www -quiet \
    >"$TMP/srv6.log" 2>&1 </dev/null &
SRV6_PID=$!
i=0
while [ $i -lt 40 ]; do
    if python3 - "$PORT6" <<'PY' >/dev/null 2>&1
import socket, sys
s = socket.socket(); s.settimeout(0.3)
try:
    s.connect(("127.0.0.1", int(sys.argv[1])))
except Exception:
    raise SystemExit(1)
finally:
    s.close()
PY
    then break; fi
    i=$((i+1)); sleep 0.2
done
"$TMP/tlsclient" "$PORT6" localhost strict "$TMP/rca.pem" >"$TMP/rsachain.out" 2>&1
rs_rc=$?
if [ "$rs_rc" -eq 0 ] && grep -q '^cert_chain=1$' "$TMP/rsachain.out" \
    && grep -q '^cert_verify=1$' "$TMP/rsachain.out" && grep -q '^http_ok=HTTP/1.0 200' "$TMP/rsachain.out"; then
    ok "RSA-signed certificate chain verified (sha256WithRSAEncryption, cert_chain=1, HTTP 200)"
else
    bad "RSA-signed chain" "rc=$rs_rc $(head -10 "$TMP/rsachain.out")"
fi
kill "$SRV6_PID" 2>/dev/null

# 9) 全 RSA 路径：RSA CA + RSA 叶证书（CertificateVerify 用 RSA-PSS）
PORT7=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
openssl s_server -accept "$PORT7" -cert "$TMP/leaf_rsa.pem" -key "$TMP/leaf_rsa.key" -tls1_3 -www -quiet \
    >"$TMP/srv7.log" 2>&1 </dev/null &
SRV7_PID=$!
i=0
while [ $i -lt 40 ]; do
    if python3 - "$PORT7" <<'PY' >/dev/null 2>&1
import socket, sys
s = socket.socket(); s.settimeout(0.3)
try:
    s.connect(("127.0.0.1", int(sys.argv[1])))
except Exception:
    raise SystemExit(1)
finally:
    s.close()
PY
    then break; fi
    i=$((i+1)); sleep 0.2
done
"$TMP/tlsclient" "$PORT7" localhost strict "$TMP/rca.pem" >"$TMP/rsafull.out" 2>&1
rf_rc=$?
if [ "$rf_rc" -eq 0 ] && grep -q '^cert_chain=1$' "$TMP/rsafull.out" \
    && grep -q '^cert_verify=1$' "$TMP/rsafull.out" && grep -q '^http_ok=HTTP/1.0 200' "$TMP/rsafull.out"; then
    ok "full RSA path: RSA CA + RSA leaf with RSA-PSS CertificateVerify (chain=1, verify=1, HTTP 200)"
else
    bad "full RSA path" "rc=$rf_rc $(head -10 "$TMP/rsafull.out")"
fi
kill "$SRV7_PID" 2>/dev/null

# 10) EKU：clientAuth-only 叶证书必须被严格模式拒绝；serverAuth 必须通过
openssl ecparam -name prime256v1 -genkey -noout -out "$TMP/eku.key" 2>/dev/null
openssl req -new -key "$TMP/eku.key" -subj "/CN=localhost" -out "$TMP/eku.csr" 2>/dev/null
openssl x509 -req -in "$TMP/eku.csr" -CA "$TMP/rca.pem" -CAkey "$TMP/rca.key" -CAcreateserial \
    -days 3 -out "$TMP/eku_cli.pem" \
    -extfile <(printf "subjectAltName=DNS:localhost\nextendedKeyUsage=clientAuth\n") 2>/dev/null
openssl x509 -req -in "$TMP/eku.csr" -CA "$TMP/rca.pem" -CAkey "$TMP/rca.key" -CAcreateserial \
    -days 3 -out "$TMP/eku_srv.pem" \
    -extfile <(printf "subjectAltName=DNS:localhost\nextendedKeyUsage=serverAuth\n") 2>/dev/null
run_eku() {  # $1=cert  $2=label
    P=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
    openssl s_server -accept "$P" -cert "$1" -key "$TMP/eku.key" -tls1_3 -www -quiet \
        >"$TMP/srv_eku.log" 2>&1 </dev/null &
    EK_PID=$!
    i=0
    while [ $i -lt 40 ]; do
        if python3 - "$P" <<'PY' >/dev/null 2>&1
import socket, sys
s = socket.socket(); s.settimeout(0.3)
try:
    s.connect(("127.0.0.1", int(sys.argv[1])))
except Exception:
    raise SystemExit(1)
finally:
    s.close()
PY
        then break; fi
        i=$((i+1)); sleep 0.2
    done
    "$TMP/tlsclient" "$P" localhost strict "$TMP/rca.pem" >"$TMP/eku_$2.out" 2>&1
    eval "eku_rc_$2=$?"
    kill "$EK_PID" 2>/dev/null
}
run_eku "$TMP/eku_cli.pem" cli
run_eku "$TMP/eku_srv.pem" srv
if [ "$eku_rc_cli" -eq 1 ] && grep -q '^fail=5$' "$TMP/eku_cli.out"; then
    ok "EKU: clientAuth-only leaf rejected by strict mode (exit 1, fail=5)"
else
    bad "EKU clientAuth rejection" "rc=$eku_rc_cli $(head -8 "$TMP/eku_cli.out")"
fi
if [ "$eku_rc_srv" -eq 0 ] && grep -q '^cert_eku=1$' "$TMP/eku_srv.out" && grep -q '^http_ok=HTTP/1.0 200' "$TMP/eku_srv.out"; then
    ok "EKU: serverAuth leaf accepted (cert_eku=1, HTTP 200)"
else
    bad "EKU serverAuth accept" "rc=$eku_rc_srv $(head -8 "$TMP/eku_srv.out")"
fi

# 10b) CRL 吊销检查：被吊销的叶证书必须被拒绝，未吊销的必须通过
# 注意：`openssl ca` 的 private_key/certificate 是**相对当前工作目录**解析的，
#       因此配置里必须写绝对路径（否则会静默失败，不产出 CRL）。
openssl ecparam -name prime256v1 -genkey -noout -out "$TMP/crlca.key" 2>/dev/null
openssl req -new -x509 -key "$TMP/crlca.key" -subj "/CN=Z CRL CA" -days 5 \
    -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -out "$TMP/crlca.pem" 2>/dev/null
make_leaf() {  # $1=key base  $2=cert out
    openssl ecparam -name prime256v1 -genkey -noout -out "$1" 2>/dev/null
    openssl req -new -key "$1" -subj "/CN=localhost" -out "$1.csr" 2>/dev/null
    openssl x509 -req -in "$1.csr" -CA "$TMP/crlca.pem" -CAkey "$TMP/crlca.key" -CAcreateserial \
        -days 3 -out "$2" -extfile <(printf "subjectAltName=DNS:localhost\nextendedKeyUsage=serverAuth\n") 2>/dev/null
}
make_leaf "$TMP/rvk.key" "$TMP/rvk.pem"
make_leaf "$TMP/nr.key" "$TMP/nr.pem"
printf "[ca]\ndefault_ca=CA_default\n[CA_default]\ndir=%s\ndatabase=%s/index.txt\ncrlnumber=%s/crlnum\ncertificate=%s/crlca.pem\nprivate_key=%s/crlca.key\ndefault_md=sha256\ndefault_crl_days=2\n" \
    "$TMP" "$TMP" "$TMP" "$TMP" "$TMP" > "$TMP/crl.cnf"
: > "$TMP/index.txt"
echo 1000 > "$TMP/crlnum"
openssl ca -batch -config "$TMP/crl.cnf" -revoke "$TMP/rvk.pem" >>"$TMP/crl.log" 2>&1
openssl ca -batch -config "$TMP/crl.cnf" -gencrl -out "$TMP/crl.pem" >>"$TMP/crl.log" 2>&1
openssl crl -in "$TMP/crl.pem" -outform DER -out "$TMP/crl.der" 2>/dev/null
serve_crl() {  # $1=cert $2=key $3=label
    P=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
    openssl s_server -accept "$P" -cert "$1" -key "$2" -tls1_3 -www -quiet >"$TMP/srv_crl.log" 2>&1 </dev/null &
    CP_PID=$!
    i=0
    while [ $i -lt 40 ]; do
        if python3 - "$P" <<'PY' >/dev/null 2>&1
import socket, sys
s = socket.socket(); s.settimeout(0.3)
try:
    s.connect(("127.0.0.1", int(sys.argv[1])))
except Exception:
    raise SystemExit(1)
finally:
    s.close()
PY
        then break; fi
        i=$((i+1)); sleep 0.2
    done
    "$TMP/tlsclient" "$P" localhost strict "$TMP/crlca.pem" "" "$TMP/crl.der" >"$TMP/crl_$3.out" 2>&1
    eval "crl_rc_$3=$?"
    kill "$CP_PID" 2>/dev/null
}
serve_crl "$TMP/rvk.pem" "$TMP/rvk.key" rvk
serve_crl "$TMP/nr.pem" "$TMP/nr.key" nr
if [ "$crl_rc_rvk" -eq 1 ] && grep -q '^fail=5$' "$TMP/crl_rvk.out"; then
    ok "CRL: revoked leaf rejected by strict mode (exit 1, fail=5)"
else
    bad "CRL revoked rejection" "rc=$crl_rc_rvk $(head -6 "$TMP/crl_rvk.out") / $(tail -3 "$TMP/crl.log" 2>/dev/null)"
fi
if [ "$crl_rc_nr" -eq 0 ] && grep -q '^cert_revoked=1$' "$TMP/crl_nr.out" && grep -q '^http_ok=HTTP/1.0 200' "$TMP/crl_nr.out"; then
    ok "CRL: non-revoked leaf accepted (cert_revoked=1, HTTP 200)"
else
    bad "CRL non-revoked accept" "rc=$crl_rc_nr $(head -6 "$TMP/crl_nr.out")"
fi

# 10c) NameConstraints：CA 只允许 .example.test，但叶证书 SAN=localhost → 必须拒绝
openssl ecparam -name prime256v1 -genkey -noout -out "$TMP/ncca.key" 2>/dev/null
openssl req -new -x509 -key "$TMP/ncca.key" -subj "/CN=Z NC CA" -days 5 \
    -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -addext "nameConstraints=critical,permitted;DNS:.example.test" -out "$TMP/ncca.pem" 2>/dev/null
openssl ecparam -name prime256v1 -genkey -noout -out "$TMP/ncleaf.key" 2>/dev/null
openssl req -new -key "$TMP/ncleaf.key" -subj "/CN=localhost" -out "$TMP/ncleaf.csr" 2>/dev/null
openssl x509 -req -in "$TMP/ncleaf.csr" -CA "$TMP/ncca.pem" -CAkey "$TMP/ncca.key" -CAcreateserial \
    -days 3 -out "$TMP/ncleaf.pem" \
    -extfile <(printf "subjectAltName=DNS:localhost\nextendedKeyUsage=serverAuth\n") 2>/dev/null
PNC=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
openssl s_server -accept "$PNC" -cert "$TMP/ncleaf.pem" -key "$TMP/ncleaf.key" -tls1_3 -www -quiet \
    >"$TMP/srv_nc.log" 2>&1 </dev/null &
NC_PID=$!
i=0
while [ $i -lt 40 ]; do
    if python3 - "$PNC" <<'PY' >/dev/null 2>&1
import socket, sys
s = socket.socket(); s.settimeout(0.3)
try:
    s.connect(("127.0.0.1", int(sys.argv[1])))
except Exception:
    raise SystemExit(1)
finally:
    s.close()
PY
    then break; fi
    i=$((i+1)); sleep 0.2
done
"$TMP/tlsclient" "$PNC" localhost strict "$TMP/ncca.pem" >"$TMP/nc.out" 2>&1
nc_rc=$?
if [ "$nc_rc" -eq 1 ] && grep -q '^fail=5$' "$TMP/nc.out" && grep -q 'dbg_chain=0' "$TMP/nc.out"; then
    ok "NameConstraints violation rejected by chain validation (exit 1, fail=5)"
else
    bad "NameConstraints rejection" "rc=$nc_rc $(head -8 "$TMP/nc.out")"
fi
kill "$NC_PID" 2>/dev/null

# 10d) P-384：secp384r1 + ecdsa-with-SHA384 证书（主机名匹配即可，无锚）
openssl ecparam -name secp384r1 -genkey -noout -out "$TMP/p384.key" 2>/dev/null
openssl req -new -x509 -key "$TMP/p384.key" -subj "/CN=localhost" -days 3 \
    -addext "subjectAltName=DNS:localhost" -addext "extendedKeyUsage=serverAuth" \
    -sha384 -out "$TMP/p384.pem" 2>/dev/null
P384=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
openssl s_server -accept "$P384" -cert "$TMP/p384.pem" -key "$TMP/p384.key" -tls1_3 -www -quiet \
    >"$TMP/srv_p384.log" 2>&1 </dev/null &
P384_PID=$!
i=0
while [ $i -lt 40 ]; do
    if python3 - "$P384" <<'PY' >/dev/null 2>&1
import socket, sys
s = socket.socket(); s.settimeout(0.3)
try:
    s.connect(("127.0.0.1", int(sys.argv[1])))
except Exception:
    raise SystemExit(1)
finally:
    s.close()
PY
    then break; fi
    i=$((i+1)); sleep 0.2
done
"$TMP/tlsclient" "$P384" localhost >"$TMP/p384.out" 2>&1
p384_rc=$?
if [ "$p384_rc" -eq 0 ] && grep -q '^cert_verify=1$' "$TMP/p384.out" && grep -q '^http_ok=HTTP/1.0 200' "$TMP/p384.out"; then
    ok "P-384 server: ecdsa_secp384r1_sha384 CertificateVerify verified (cert_verify=1, HTTP 200)"
else
    bad "P-384 server" "rc=$p384_rc $(head -8 "$TMP/p384.out")"
fi
kill "$P384_PID" 2>/dev/null

# 11) KeyUpdate：客户端发 KeyUpdate(request_update=1)，服务器回自己的 KeyUpdate，
#     双方密钥各前进一代后应用数据仍可正常收发（用 RSA 根锚的服务器）
PORT8=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
openssl s_server -accept "$PORT8" -cert "$TMP/eku_srv.pem" -key "$TMP/eku.key" -tls1_3 -www -quiet \
    >"$TMP/srv8.log" 2>&1 </dev/null &
SRV8_PID=$!
i=0
while [ $i -lt 40 ]; do
    if python3 - "$PORT8" <<'PY' >/dev/null 2>&1
import socket, sys
s = socket.socket(); s.settimeout(0.3)
try:
    s.connect(("127.0.0.1", int(sys.argv[1])))
except Exception:
    raise SystemExit(1)
finally:
    s.close()
PY
    then break; fi
    i=$((i+1)); sleep 0.2
done
"$TMP/tlsclient" "$PORT8" localhost strict "$TMP/rca.pem" ku >"$TMP/ku.out" 2>&1
ku_rc=$?
if [ "$ku_rc" -eq 0 ] && grep -q '^keyupdate_rc=0$' "$TMP/ku.out" \
    && grep -q '^http_ok=HTTP/1.0 200' "$TMP/ku.out"; then
    ok "KeyUpdate: client sends KeyUpdate, server answers with its own, traffic continues (HTTP 200)"
else
    bad "KeyUpdate" "rc=$ku_rc $(head -8 "$TMP/ku.out")"
fi
# HTTPS 便捷 API：std.http_client.https_get_with_trust（独立服务器实例）
PORT9=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
openssl s_server -accept "$PORT9" -cert "$TMP/eku_srv.pem" -key "$TMP/eku.key" -tls1_3 -www -quiet \
    >"$TMP/srv9.log" 2>&1 </dev/null &
SRV9_PID=$!
i=0
while [ $i -lt 40 ]; do
    if python3 - "$PORT9" <<'PY' >/dev/null 2>&1
import socket, sys
s = socket.socket(); s.settimeout(0.3)
try:
    s.connect(("127.0.0.1", int(sys.argv[1])))
except Exception:
    raise SystemExit(1)
finally:
    s.close()
PY
    then break; fi
    i=$((i+1)); sleep 0.2
done
if "$Z" build tests/tls13/https_get.z -o "$TMP/httpsget" >"$TMP/httpsget.log" 2>&1; then
    "$TMP/httpsget" "$PORT9" "$TMP/rca.pem" >"$TMP/https.out" 2>&1
    hg_rc=$?
    if [ "$hg_rc" -eq 0 ] && grep -q 'status_line=HTTP/1.0 200' "$TMP/https.out"; then
        ok "https_get_with_trust returns HTTP/1.0 200 through std.http_client"
    else
        bad "https_get_with_trust" "rc=$hg_rc $(head -6 "$TMP/https.out")"
    fi
else
    bad "build https_get" "$(tail -5 "$TMP/httpsget.log")"
fi
kill "$SRV9_PID" 2>/dev/null
kill "$SRV8_PID" 2>/dev/null

# 12) 非 TLS 端点：握手必须以协议/IO 错误失败（不是崩溃、不是 0 退出）
python3 -c '
import socket, sys, time
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0)); s.listen(4)
print(s.getsockname()[1], flush=True)
c, _ = s.accept()
time.sleep(1.2)
c.close(); s.close()
' > "$TMP/plainport" 2>/dev/null &
PLAIN_PID=$!
i=0
while [ ! -s "$TMP/plainport" ] && [ $i -lt 30 ]; do i=$((i+1)); sleep 0.1; done
PLAIN_PORT=$(head -1 "$TMP/plainport" 2>/dev/null)
if [ -n "$PLAIN_PORT" ]; then
    "$TMP/tlsclient" "$PLAIN_PORT" >"$TMP/plain.out" 2>&1
    plain_rc=$?
    if [ "$plain_rc" -eq 1 ] && grep -q '^fail=' "$TMP/plain.out"; then
        ok "non-TLS peer -> handshake failure (exit 1, $(cat "$TMP/plain.out"))"
    else
        bad "non-TLS peer" "rc=$plain_rc out=$(cat "$TMP/plain.out" | head -5)"
    fi
    kill "$PLAIN_PID" 2>/dev/null
else
    bad "non-TLS peer setup"
fi

echo
echo "tls13 tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
exit 0
