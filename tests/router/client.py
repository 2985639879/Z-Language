#!/usr/bin/env python3
"""M3-8 router e2e client: 50 static routes + params + middleware + 404/405."""
import http.client
import sys


def req(port, path, method="GET"):
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    try:
        c.request(method, path, headers={"Connection": "close"})
        r = c.getresponse()
        body = r.read()
        hs = {k.lower(): v for k, v in r.getheaders()}
        return r.status, hs, body
    finally:
        c.close()


def main():
    if len(sys.argv) != 2:
        print("usage: client.py PORT")
        return 2
    port = int(sys.argv[1])
    ok = True

    # 50 静态路由：body 回显 path
    static_ok = True
    for i in range(50):
        path = f"/r/{i}"
        try:
            st, _hs, body = req(port, path)
        except Exception as e:  # noqa: BLE001
            print(f"FAIL static {path} ({e})")
            return 1
        if st != 200 or body != path.encode():
            static_ok = False
            print(f"FAIL static {path} status={st} body={body!r}")
            break
    if static_ok:
        print("route_50_ok")
    else:
        ok = False

    # 参数路由
    try:
        st, _hs, body = req(port, "/users/42")
        st2, _hs2, body2 = req(port, "/files/readme/meta")
        if st == 200 and body == b"42" and st2 == 200 and body2 == b"readme":
            print("param_ok")
        else:
            print(f"FAIL param users=({st},{body!r}) files=({st2},{body2!r})")
            ok = False
    except Exception as e:  # noqa: BLE001
        print(f"FAIL param ({e})")
        ok = False

    # 中间件：普通路由加 X-MW；/blocked 短路 403
    try:
        st, hs, _body = req(port, "/r/0")
        st2, hs2, body2 = req(port, "/blocked")
        if hs.get("x-mw") == "1" and st2 == 403 and hs2.get("x-mw") == "1" and body2 == b"blocked by middleware":
            print("middleware_ok")
        else:
            print(f"FAIL middleware hs={hs} st2={st2} hs2={hs2}")
            ok = False
    except Exception as e:  # noqa: BLE001
        print(f"FAIL middleware ({e})")
        ok = False

    # 405 / 404
    try:
        st, _hs, _body = req(port, "/r/0", method="POST")
        st2, _hs2, _body2 = req(port, "/nope")
        if st == 405 and st2 == 404:
            print("m405_404_ok")
        else:
            print(f"FAIL 405/404 ({st},{st2})")
            ok = False
    except Exception as e:  # noqa: BLE001
        print(f"FAIL 405/404 ({e})")
        ok = False

    if ok:
        print("router_client_ok")
        return 0
    return 1


if __name__ == "__main__":
    sys.exit(main())
