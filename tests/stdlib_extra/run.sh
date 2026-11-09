#!/bin/sh
# M2-13 stdlib 扩展 e2e（RFC-0014）：args/env/文件/JSON/编码/集合/时间/随机。
#
#   bash tests/stdlib_extra/run.sh
#
# 构建 program.z，传 args + 设置 env，运行 3 次对比输出一致，并断言关键输出行；
# 覆盖 fs 不存在错误路径。仅本地文件操作；失败/bocked 不伪造结果。

set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2
export PATH="$ROOT/.toolchain/bin:$PATH"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/z-stdlib-extra.XXXXXX") || exit 2
trap 'rm -rf "$TMP"' EXIT HUP INT TERM
BIN="$TMP/program"
DATA="$TMP/data.txt"
MISSING="$TMP/missing.txt"

echo "== Z stdlib extra e2e (RFC-0014) =="

if ! ./z build tests/stdlib_extra/program.z -o "$BIN" >"$TMP/build.log" 2>&1; then
    echo "stdlib_extra tests: BLOCKED (build failed; see below)"
    tail -20 "$TMP/build.log"
    exit 2
fi

pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; [ $# -ge 2 ] && [ -n "$2" ] && printf '%s\n' "$2" | sed 's/^/     /' | tail -10; }

prev=""
stable=1
for i in 1 2 3; do
    out="$TMP/out.$i"
    if ! Z_EXTRA=envvalue "$BIN" hello "$DATA" "$MISSING" "$TMP/enc.gz" "$TMP/enc.z" "$TMP/enc_fixed.gz" "$TMP/enc_fixed.z" >"$out" 2>"$TMP/err.$i"; then
        bad "run #$i" "nonzero exit
$(tail -10 "$TMP/err.$i")"
        continue
    fi
    if [ -n "$prev" ] && ! cmp -s "$prev" "$out"; then
        stable=0
        bad "run #$i output differs from previous"
    fi
    prev="$out"
done
[ "$stable" -eq 1 ] && ok "3x runs produce identical output" || true

out="$TMP/out.1"
need() {
    name=$1
    pat=$2
    if grep -qF -- "$pat" "$out" 2>/dev/null; then
        ok "$name"
    else
        bad "$name" "missing '$pat' in output:
$(cat "$out" 2>/dev/null | head -30)"
    fi
}
need "argc >= 1" "argc_ge1=true"
need "argv[1] passed" "arg1=hello"
need "env passed" "env=envvalue"
need "fs exists" "fs_exists=true"
need "fs read back" "fs_read=z-m2-13"
need "fs size" "fs_size=8"
need "fs missing -> not_found" "fs_missing=not_found"
need "JSON parse field" "json_a=1"
need "JSON render" 'json_render={"a":1,"b":["x",true],"c":-2.500000}'
need "hex encode" "hex=6869"
need "hex decode" "hexd=hi"
need "base64 encode" "b64=aGk="
need "base64 decode" "b64d=hi"
need "Vec len" "vec_len=5"
need "StrMap get" "map_k=9"
need "StringBuilder" "sb=m2-13"
need "ISO8601 epoch" "epoch=1970-01-01T00:00:00Z"
need "ISO8601 known" "known_date=2023-11-14T22:13:20Z"
need "rand_below bounds" "rand_below_ok=true"
need "rand_i64 bounds" "rand_range_ok=true"
need "UTF-8 validate" "utf8_valid=true"
need "UTF-8 codepoint len" "utf8_len=3"
need "UTF-8 ascii" "utf8_ascii=true"
need "UTF-8 invalid rejected" "utf8_invalid_ok=false"
need "UTF-8 encode/decode roundtrip" "utf8_roundtrip=true"
need "UTF-8 boundaries" "utf8_boundary=true"
need "UTF-8 codepoint count" "utf8_count=2"
need "SHA-256 abc vector" "sha256_abc=ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
need "HMAC-SHA256 RFC4231 vector" "hmac_ok=true"
need "CSPRNG two draws differ" "secure_random_ok=true"
need "CLI verbose flag" "cli_verbose=true"
need "CLI --out value" "cli_out=x.txt"
need "CLI positional" "cli_pos=file.z"
need "CLI exit code usage" "cli_exit_code=2"
need "CLI env name" "cli_env=Z_LOG_LEVEL"
need "FixedBuffer used/reset" "fb_ok=true"
need "CheckedSlice bounds error" "checked_slice_ok=true"
need "Deque ring buffer" "deque_ok=true"
need "PriorityQueue min-heap" "pq_ok=true"
need "TokenBucket capacity/refill" "ratelimit_ok=true"
need "SlidingWindow limit" "sliding_window_ok=true"
need "FixedPool reuse" "pool_ok=true"
need "Secrets mask" "mask=su***23"
need "audit_redact_key" "audit_ok=true"
need "TLV u64 roundtrip" "serialize_u64=42"
need "TLV str roundtrip" "serialize_str=z-tlv"
need "TLV roundtrip ok" "serialize_ok=true"
need "i18n lookup" "i18n_hello=你好"
need "i18n missing fallback" "i18n_missing=missing.key"
need "i18n plural/thousands" "i18n_ok=true"
need "i18n thousands" "thousands=1,234,567"
need "SHA-1 abc vector" "sha1_abc=a9993e364706816aba3e25717850c26c9cd0d89d"
need "HMAC-SHA1 vector" "hmac_sha1_ok=true"
need "base64 encode" "b64_crypto=aGk="
need "SHA1/HMAC/base64 ok" "sha1_hmac_b64_ok=true"
need "URL encode" "url_encode=a%20b%26c"
need "URL roundtrip" "url_ok=true"
need "RFC3339 format" "rfc3339=2023-11-14T22:13:20Z"
need "RFC3339 offset parse" "rfc3339_ok=true"
need "config section lookup" "config_port=9000"
need "config load ok" "config_ok=true"
need "config resolve priority" "config_resolve=cli-value"
need "config layers override" "config_layers_ok=true"
need "CRC32 vector" "crc32=3421780262"
need "gzip decode" "gzip_ok=true"
need "zlib decode" "zlib_ok=true"
need "compress + truncated error" "compress_ok=true"
need "Arc count" "arc_count=1"
need "Arc retain count" "arc_retain_count=2"
need "Arc drop callback" "arc_drop_count=1"
need "Arc basic ok" "arc_ok=true"
need "Arc concurrent" "arc_concurrent_ok=true"
need "gzip encode roundtrip" "gzip_encode_ok=true"
need "zlib encode roundtrip" "zlib_encode_ok=true"
need "gzip fixed roundtrip" "gzip_fixed_ok=true"
need "gzip fixed ratio<0.5" "gzip_fixed_ratio_ok=true"
need "template escape" "template_escape_ok=true"
need "template render escaped+raw" "template_render_ok=true"
need "csrf hmac verify" "csrf_ok=true"
need "template context filters" "template_filters_ok=true"
need "template unknown filter error" "template_filter_error_ok=true"
need "secure_zero" "secure_zero_ok=true"
need "metrics multi-label render" "metrics_multi_render_ok=true"
need "metrics no-label compat" "metrics_plain_compat_ok=true"
need "metrics OTLP multi attributes" "metrics_otlp_multi_ok=true"
need "template auto contexts" "template_auto_ok=true"
need "template auto explicit priority" "template_auto_explicit_ok=true"
need "final marker" "stdlib_extra_ok"

if python3 -c 'import gzip,sys
data=gzip.decompress(open(sys.argv[1],"rb").read())
sys.exit(0 if data==b"hello gzip encode stored" else 1)' "$TMP/enc.gz" 2>/dev/null; then
    ok "python gzip.decompress of stored stream"
else
    bad "python gzip.decompress of stored stream"
fi
if python3 -c 'import sys,zlib
data=zlib.decompress(open(sys.argv[1],"rb").read())
sys.exit(0 if data==b"hello gzip encode stored" else 1)' "$TMP/enc.z" 2>/dev/null; then
    ok "python zlib.decompress of stored stream"
else
    bad "python zlib.decompress of stored stream"
fi
if python3 -c 'import gzip,sys
data=gzip.decompress(open(sys.argv[1],"rb").read())
sys.exit(0 if len(data)==2048 and all(data[i]==97+(i%4) for i in range(2048)) else 1)' "$TMP/enc_fixed.gz" 2>/dev/null; then
    ok "python gzip.decompress of fixed-Huffman stream"
else
    bad "python gzip.decompress of fixed-Huffman stream"
fi
if python3 -c 'import sys,zlib
data=zlib.decompress(open(sys.argv[1],"rb").read())
sys.exit(0 if len(data)==2048 and all(data[i]==97+(i%4) for i in range(2048)) else 1)' "$TMP/enc_fixed.z" 2>/dev/null; then
    ok "python zlib.decompress of fixed-Huffman stream"
else
    bad "python zlib.decompress of fixed-Huffman stream"
fi

echo
echo "stdlib_extra tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
exit 0
