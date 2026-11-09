#!/usr/bin/env python3
"""M3-24 security e2e 客户端：模板转义 + CSRF 403/200。"""
import http.client
import re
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

    # 1) 模板转义：name 含 <script> 必须被转义，不得原样出现
    payload = '<script>alert(1)</script>'
    q = "%3Cscript%3Ealert(1)%3C/script%3E"
    st, _hs, body = req(port, "GET", f"/page?name={q}")
    text = body.decode("utf-8", "replace")
    if st == 200 and "&lt;script&gt;alert(1)&lt;/script&gt;" in text and "<script>alert(1)" not in text:
        print("html_escaped_ok")
    else:
        print(f"FAIL html_escape status={st} body={text[:300]!r}")
        ok = False

    # 1b) JS 上下文：{{js:}} 必须把 < 转成 \\x3C，不得出现原始 </script 注入
    js_line = 'var v = "\\x3Cscript\\x3Ealert(1)\\x3C/script\\x3E";'
    if js_line in text:
        print("js_context_ok")
    else:
        print(f"FAIL js_context missing escaped JS line")
        ok = False

    # 1c) 属性上下文：{{attr:}} 双引号/尖括号实体化
    if 'data-x="&lt;script&gt;alert(1)&lt;/script&gt;"' in text:
        print("attr_context_ok")
    else:
        print(f"FAIL attr_context")
        ok = False

    # 1d) auto 上下文推断：文本/属性 HTML 转义，script 内 JS 转义，无原始注入
    q2 = "%3Cscript%3Ealert(1)%3C/script%3E"
    st, _hs, abody = req(port, "GET", f"/auto?name={q2}")
    atext = abody.decode("utf-8", "replace")
    if (st == 200 and atext.count("&lt;script&gt;alert(1)&lt;/script&gt;") >= 2
            and "<script>alert(1)" not in atext):
        print("auto_text_attr_ok")
    else:
        print(f"FAIL auto_text_attr status={st} body={atext[:300]!r}")
        ok = False
    if st == 200 and 'var v="\\x3Cscript\\x3Ealert(1)\\x3C/script\\x3E";' in atext:
        print("auto_js_ok")
    else:
        print(f"FAIL auto_js body={atext[:300]!r}")
        ok = False

    # 2) 隐藏 token 出现且为 64 hex
    m = re.search(r'name="_csrf" value="([0-9a-f]{64})"', text)
    if m:
        print("csrf_token_present")
        token = m.group(1)
    else:
        print("FAIL csrf_token missing")
        ok = False
        token = "0" * 64

    # 3) 正确 CSRF → 200
    st, _hs, body = req(port, "POST", "/submit", f"_csrf={token}",
                        {"Content-Type": "application/x-www-form-urlencoded",
                         "Cookie": "session=sess-e2e-1"})
    if st == 200 and b'"ok":true' in body:
        print("csrf_valid_200")
    else:
        print(f"FAIL csrf_valid status={st} body={body!r}")
        ok = False

    # 4) 错误 CSRF → 403
    st, _hs, body = req(port, "POST", "/submit", "_csrf=" + "0" * 64,
                        {"Content-Type": "application/x-www-form-urlencoded",
                         "Cookie": "session=sess-e2e-1"})
    if st == 403 and b'"csrf_invalid"' in body:
        print("csrf_invalid_403")
    else:
        print(f"FAIL csrf_invalid status={st} body={body!r}")
        ok = False

    # 5) 缺失 CSRF → 403
    st, _hs, body = req(port, "POST", "/submit", "x=1",
                        {"Content-Type": "application/x-www-form-urlencoded",
                         "Cookie": "session=sess-e2e-1"})
    if st == 403:
        print("csrf_missing_403")
    else:
        print(f"FAIL csrf_missing status={st} body={body!r}")
        ok = False

    if ok:
        print("security_client_ok")
        return 0
    return 1


if __name__ == "__main__":
    sys.exit(main())
