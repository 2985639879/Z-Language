#!/usr/bin/env python3
"""M3-5 HTTP 限流/过载 e2e client.

Usage: python3 client.py PORT
Checks: /api 前 5 个 200、后续 429 + Retry-After: 1 + JSON code=rate_limited；
/limited 并发 8 请求出现 503 overloaded（且至少有 200）。
"""

import http.client
import sys
import threading
import time

FAILS = []


def req(port, path):
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    try:
        c.request("GET", path, headers={"Connection": "close"})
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

    # 1) 突发 10 个 /api：前 5 个 200，后续 429
    #    先等待令牌桶回满（5/s → 1.05s），使脚本 3 次重复运行结果一致。
    time.sleep(1.05)
    codes = []
    retry_ok = True
    json_ok = True
    for _ in range(10):
        try:
            st, hs, body = req(port, "/api")
        except Exception as e:  # noqa: BLE001
            print(f"FAIL request ({e})")
            return 1
        codes.append(st)
        if st == 429:
            if hs.get("retry-after") != "1":
                retry_ok = False
            if b'"code":"rate_limited"' not in body:
                json_ok = False
    n200 = sum(1 for c in codes if c == 200)
    n429 = sum(1 for c in codes if c == 429)
    if n200 == 5 and n429 == 5 and retry_ok and json_ok:
        print("rate_ok=true")
        print(f"rate_200={n200}")
        print(f"rate_429={n429}")
        print("rate_retry=1")
        print("rate_json=rate_limited")
    else:
        print(f"rate_ok=false codes={codes} retry_ok={retry_ok} json_ok={json_ok}")
        ok = False

    # 2) 并发 8 个 /limited（server in-flight limit=1 + 20ms 模拟工作）
    results = []
    lock = threading.Lock()

    def worker():
        try:
            st, hs, body = req(port, "/limited")
            rec = (st, hs.get("content-type", ""), body)
        except Exception as e:  # noqa: BLE001
            rec = (0, "", str(e).encode())
        with lock:
            results.append(rec)

    ts = [threading.Thread(target=worker) for _ in range(8)]
    for t in ts:
        t.start()
    for t in ts:
        t.join()

    statuses = [r[0] for r in results]
    n503 = sum(1 for s in statuses if s == 503)
    nok = sum(1 for s in statuses if s == 200)
    overloaded_json = all(b'"code":"overloaded"' in r[2] for r in results if r[0] == 503)
    statuses_ok = all(s in (200, 503) for s in statuses)
    if n503 >= 1 and nok >= 1 and statuses_ok and overloaded_json:
        print("overload_ok=true")
    else:
        print(f"overload_ok=false statuses={statuses} overloaded_json={overloaded_json}")
        ok = False

    if ok:
        print("ratelimit_client_ok")
        return 0
    return 1


if __name__ == "__main__":
    sys.exit(main())
