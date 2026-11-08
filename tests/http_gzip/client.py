#!/usr/bin/env python3
"""M3-17 HTTP gzip 服务端 e2e 客户端（python，raw socket/HTTPConnection）。"""
import gzip
import http.client
import sys


def req(port, method, path, body=None, headers=None):
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    try:
        c.request(method, path, body=body, headers=headers or {})
        r = c.getresponse()
        data = r.read()
        hs = {k.lower(): v for k, v in r.getheaders()}
        return r.status, hs, data
    finally:
        c.close()


def main():
    if len(sys.argv) != 2:
        print("usage: client.py PORT")
        return 2
    port = int(sys.argv[1])
    ok = True

    # 1) gzip 请求体 → 服务端解码后回显
    try:
        plain = b"hello gzip request"
        packed = gzip.compress(plain, mtime=0)
        st, hs, body = req(port, "POST", "/echo", packed,
                           {"Content-Encoding": "gzip", "Content-Length": str(len(packed)),
                            "Content-Type": "text/plain"})
        if st == 200 and body == plain:
            print("request_gzip_ok")
        else:
            print(f"FAIL request_gzip status={st} body={body!r}")
            ok = False
    except Exception as e:  # noqa: BLE001
        print(f"FAIL request_gzip ({e})")
        ok = False

    # 2) 坏 gzip → 400 + JSON code bad_encoding
    try:
        bad = b"definitely-not-gzip"
        st, _hs, body = req(port, "POST", "/echo", bad,
                            {"Content-Encoding": "gzip", "Content-Length": str(len(bad))})
        if st == 400 and b'"code":"bad_encoding"' in body:
            print("bad_encoding_400")
        else:
            print(f"FAIL bad_encoding status={st} body={body!r}")
            ok = False
    except Exception as e:  # noqa: BLE001
        print(f"FAIL bad_encoding ({e})")
        ok = False

    # 3) gzip 炸弹（解压后 1.5MiB > 1MiB 上限）→ 413
    try:
        big = gzip.compress(b"\0" * (1536 * 1024), mtime=0)
        st, _hs, body = req(port, "POST", "/echo", big,
                            {"Content-Encoding": "gzip", "Content-Length": str(len(big))})
        if st == 413 and b'"code":"payload_too_large"' in body:
            print("bomb_413")
        else:
            print(f"FAIL bomb status={st} body={body[:60]!r}")
            ok = False
    except Exception as e:  # noqa: BLE001
        print(f"FAIL bomb ({e})")
        ok = False

    # 4) 无编码请求行为不变（原样回显）
    try:
        st, _hs, body = req(port, "POST", "/echo", b"plain-body",
                            {"Content-Length": "10", "Content-Type": "text/plain"})
        if st == 200 and body == b"plain-body":
            print("no_encoding_ok")
        else:
            print(f"FAIL no_encoding status={st} body={body!r}")
            ok = False
    except Exception as e:  # noqa: BLE001
        print(f"FAIL no_encoding ({e})")
        ok = False

    if ok:
        print("http_gzip_client_ok")
        return 0
    return 1


if __name__ == "__main__":
    sys.exit(main())
