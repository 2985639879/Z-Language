#!/usr/bin/env python3
"""M3-3 std.frontend e2e client: HTML/static/security headers/SPA/escape.

Usage: python3 client.py PORT ; exit 0 when all checks pass.
"""

import http.client
import sys

SECRET = b"TOPSECRET"


def fail(name, detail=""):
    print(f"FAIL {name}" + (f" ({detail})" if detail else ""))
    return False


def req(port, path, headers=None):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    try:
        conn.request("GET", path, headers=headers or {})
        r = conn.getresponse()
        body = r.read()
        hs = {k.lower(): v for k, v in r.getheaders()}
        return r.status, hs, body
    finally:
        conn.close()


def main():
    if len(sys.argv) != 2:
        print("usage: client.py PORT")
        return 2
    port = int(sys.argv[1])
    ok = True

    # 1. HTML 200 + Content-Type + 默认安全头
    try:
        st, hs, body = req(port, "/")
        if st == 200 and "text/html" in hs.get("content-type", "") and b"Hello Z frontend" in body:
            pass
        else:
            ok = fail("html", f"status={st} ct={hs.get('content-type')}") and ok
        if hs.get("x-content-type-options") == "nosniff":
            print("html_ok")
        else:
            ok = fail("html headers", str(hs)) and ok
        if hs.get("referrer-policy") == "no-referrer" and hs.get("x-frame-options") == "DENY":
            print("security_headers_ok")
        else:
            ok = fail("security headers", str(hs)) and ok
    except Exception as e:  # noqa: BLE001
        ok = fail("html", str(e)) and ok

    # 2. override headers（同名默认头被覆盖）
    try:
        st, hs, body = req(port, "/override")
        if st == 200 and hs.get("x-frame-options") == "SAMEORIGIN" and hs.get("x-extra") == "1":
            print("override_ok")
        else:
            ok = fail("override", f"status={st} hs={hs}") and ok
    except Exception as e:  # noqa: BLE001
        ok = fail("override", str(e)) and ok

    # 3. CSS/JS Content-Type + Cache-Control + Content-Length
    try:
        st, hs, body = req(port, "/static/style.css")
        if st == 200 and "text/css" in hs.get("content-type", "") and b"color: red" in body:
            print("css_ok")
        else:
            ok = fail("css", f"status={st} ct={hs.get('content-type')}") and ok
        if "max-age=3600" in hs.get("cache-control", "") and int(hs.get("content-length", "-1")) == len(body):
            print("cache_length_ok")
        else:
            ok = fail("cache/content-length", str(hs)) and ok
        st2, hs2, body2 = req(port, "/static/app.js")
        if st2 == 200 and "javascript" in hs2.get("content-type", "") and b"z-frontend" in body2:
            print("js_ok")
        else:
            ok = fail("js", f"status={st2} ct={hs2.get('content-type')}") and ok
    except Exception as e:  # noqa: BLE001
        ok = fail("static", str(e)) and ok

    # 4. 缺失 → 404
    try:
        st, _hs, _body = req(port, "/static/missing.css")
        if st == 404:
            print("missing_404")
        else:
            ok = fail("missing", f"status={st}") and ok
    except Exception as e:  # noqa: BLE001
        ok = fail("missing", str(e)) and ok

    # 5. 路径遍历（原始 / URL 编码 / 绝对路径）→ 拒绝且不泄漏 secret
    for name, path in (
        ("traversal_denied", "/static/../secret.txt"),
        ("traversal_encoded_denied", "/static/%2e%2e%2fsecret.txt"),
        ("traversal_absolute_denied", "/static//etc/passwd"),
    ):
        try:
            st, _hs, body = req(port, path)
            if st in (400, 403) and SECRET not in body:
                print(name)
            else:
                ok = fail(name, f"status={st} body={body[:40]!r}") and ok
        except Exception as e:  # noqa: BLE001
            ok = fail(name, str(e)) and ok

    # 6. SPA fallback：Accept text/html → index；Accept JSON → 404
    try:
        st, hs, body = req(port, "/app/some/route", {"Accept": "text/html"})
        if st == 200 and "text/html" in hs.get("content-type", "") and b"Hello Z frontend" in body:
            print("spa_fallback_ok")
        else:
            ok = fail("spa fallback", f"status={st} body={body[:40]!r}") and ok
        st2, _hs2, _body2 = req(port, "/app/some/route", {"Accept": "application/json"})
        if st2 == 404:
            print("spa_json_404")
        else:
            ok = fail("spa json", f"status={st2}") and ok
    except Exception as e:  # noqa: BLE001
        ok = fail("spa", str(e)) and ok

    # 7. html_escape 输出
    try:
        st, _hs, body = req(port, "/escape")
        expected = b"&lt;b&gt;&amp;&quot;&#39;"
        if st == 200 and body == expected:
            print("escape_ok")
        else:
            ok = fail("escape", f"status={st} body={body!r}") and ok
    except Exception as e:  # noqa: BLE001
        ok = fail("escape", str(e)) and ok

    if ok:
        print("frontend_client_ok")
        return 0
    return 1


if __name__ == "__main__":
    sys.exit(main())
