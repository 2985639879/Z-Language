#!/usr/bin/env python3
"""M2-10 HTTP/1.1 server end-to-end gate (RFC-0011).

Starts tests/http/server_main.z on 127.0.0.1:0 (PORT=<n> on stdout), then exercises
GET /, GET /hello/:name (Router param), 404, 405, POST echo, keep-alive, chunked
request bodies, concurrent requests (bounded pool), 413 body limit, 400 malformed
request, HEAD (no body), SIGTERM graceful shutdown (exit 0 + port released) and the
scope-cancel shutdown path (tests/http/scope_shutdown_main.z).

Loopback only; every request has a 10 s timeout; the whole script is bounded.
The suite runs 3 iterations and prints a summary; any failure exits 1 and prints the
server stderr tail. No fake results: if the server cannot be built/started (compiler
or runtime feature missing) the script reports BLOCKED and exits 2.

Usage: bash tests/http/run.sh
"""

import http.client
import os
import socket
import subprocess
import sys
import threading
import time

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
HTTP_DIR = os.path.join(ROOT, "tests", "http")
TMP = "/tmp/z-http-e2e"
CLIENT_TIMEOUT = 10.0
ITERATIONS = 3
BODY_LIMIT = 1024 * 1024


class Blocked(Exception):
    pass


class Ctx:
    def __init__(self):
        self.passed = 0
        self.failed = 0
        self.server_proc = None

    def ok(self, name):
        self.passed += 1
        print(f"ok   {name}", flush=True)

    def bad(self, name, detail=""):
        self.failed += 1
        print(f"FAIL {name}", flush=True)
        if detail:
            print("     " + str(detail).strip().replace("\n", "\n     ")[-1500:], flush=True)


def run(cmd, timeout, what, cwd=ROOT):
    try:
        return subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired as exc:
        raise Blocked(f"{what}: timed out after {timeout}s") from exc


def build():
    os.makedirs(TMP, exist_ok=True)
    progs = {
        "server": ["tests/http/server_main.z", "-o", f"{TMP}/server_main"],
        "scope": ["tests/http/scope_shutdown_main.z", "-o", f"{TMP}/scope_shutdown_main"],
        "coexist": ["tests/http/coexist_main.z", "-o", f"{TMP}/coexist_main"],
    }
    for name, args in progs.items():
        proc = run(["./z", "build"] + args, 300, f"build {name}")
        if proc.returncode != 0:
            raise Blocked(
                f"build {name} failed (compiler/runtime feature not ready):\n"
                + (proc.stdout + proc.stderr).strip()[-4000:]
            )
    return {
        "server": f"{TMP}/server_main",
        "scope": f"{TMP}/scope_shutdown_main",
        "coexist": f"{TMP}/coexist_main",
    }


def start_server(bin_path, label="server"):
    proc = subprocess.Popen(
        [bin_path],
        cwd=ROOT,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        bufsize=1,
    )
    deadline = time.time() + 10.0
    port = None
    while time.time() < deadline:
        line = proc.stdout.readline()
        if line == "":
            if proc.poll() is not None:
                err = proc.stderr.read()
                raise Blocked(f"{label}: exited before PORT (rc={proc.returncode}):\n{err[-3000:]}")
            continue
        if line.startswith("PORT="):
            port = int(line.strip().split("=", 1)[1])
            break
    if port is None:
        proc.kill()
        raise Blocked(f"{label}: no PORT line within 10s")
    return proc, port


def stop_server(proc, timeout=10.0):
    if proc.poll() is None:
        proc.terminate()
    try:
        proc.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait(timeout=5)
        return None, "timeout waiting for graceful exit"
    err = proc.stderr.read()
    return proc.returncode, err


def read_http_response(sock, timeout=CLIENT_TIMEOUT):
    sock.settimeout(timeout)
    data = b""
    while b"\r\n\r\n" not in data:
        chunk = sock.recv(4096)
        if not chunk:
            break
        data += chunk
    head, _, rest = data.partition(b"\r\n\r\n")
    return head.decode("latin-1", "replace"), rest


def raw_request(port, raw, read_body=True):
    sock = socket.create_connection(("127.0.0.1", port), timeout=CLIENT_TIMEOUT)
    try:
        sock.sendall(raw)
        head, rest = read_http_response(sock)
        body = rest
        if read_body:
            header_map = {}
            for line in head.split("\r\n")[1:]:
                if ":" in line:
                    k, v = line.split(":", 1)
                    header_map[k.strip().lower()] = v.strip()
            length = int(header_map.get("content-length", "0") or 0)
            while len(body) < length:
                chunk = sock.recv(65536)
                if not chunk:
                    break
                body += chunk
            body = body[:length]
        status = int(head.split(" ")[1]) if " " in head else 0
        return status, head, body
    finally:
        sock.close()


def http_req(port, method, path, body=None, headers=None, conn=None):
    own = conn is None
    if own:
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=CLIENT_TIMEOUT)
    try:
        conn.request(method, path, body=body, headers=headers or {})
        resp = conn.getresponse()
        data = resp.read()
        return resp.status, dict(resp.getheaders()), data
    finally:
        if own:
            conn.close()


def wait_port_free(port, timeout=5.0):
    deadline = time.time() + timeout
    last = None
    while time.time() < deadline:
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            s.bind(("127.0.0.1", port))
            return True
        except OSError as exc:
            last = exc
            time.sleep(0.05)
        finally:
            s.close()
    return False


def test_http_suite(ctx, port):
    # 1. GET /
    try:
        st, hdrs, body = http_req(port, "GET", "/")
        if st == 200 and body == b"hello from z":
            ctx.ok("GET / -> 200 hello from z")
        else:
            ctx.bad("GET /", f"status={st} body={body!r}")
    except Exception as exc:  # noqa: BLE001
        ctx.bad("GET /", exc)

    # 2. GET /hello/:name（Router 参数 + 中间件头）
    try:
        st, hdrs, body = http_req(port, "GET", "/hello/alice")
        if st == 200 and body == b"alice" and hdrs.get("X-MW") == "1":
            ctx.ok("GET /hello/:name -> 200 param body, middleware header")
        else:
            ctx.bad("GET /hello/:name", f"status={st} body={body!r} headers={hdrs}")
    except Exception as exc:  # noqa: BLE001
        ctx.bad("GET /hello/:name", exc)

    # 3. 404
    try:
        st, _, _ = http_req(port, "GET", "/nope")
        if st == 404:
            ctx.ok("GET /nope -> 404")
        else:
            ctx.bad("GET /nope", f"status={st}")
    except Exception as exc:  # noqa: BLE001
        ctx.bad("GET /nope", exc)

    # 4. 405（路径存在但方法不符）
    try:
        st, _, _ = http_req(port, "GET", "/echo")
        if st == 405:
            ctx.ok("GET /echo -> 405 method not allowed")
        else:
            ctx.bad("GET /echo (405)", f"status={st}")
    except Exception as exc:  # noqa: BLE001
        ctx.bad("GET /echo (405)", exc)

    # 5. POST echo（Content-Length）
    try:
        st, _, body = http_req(port, "POST", "/echo", body=b"abc", headers={"Content-Length": "3"})
        if st == 200 and body == b"abc":
            ctx.ok("POST /echo -> 200 echo body")
        else:
            ctx.bad("POST /echo", f"status={st} body={body!r}")
    except Exception as exc:  # noqa: BLE001
        ctx.bad("POST /echo", exc)

    # 6. keep-alive：同一连接两次请求
    try:
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=CLIENT_TIMEOUT)
        st1, _, b1 = http_req(port, "GET", "/", conn=conn)
        st2, _, b2 = http_req(port, "GET", "/hello/bob", conn=conn)
        conn.close()
        if (st1, b1) == (200, b"hello from z") and (st2, b2) == (200, b"bob"):
            ctx.ok("keep-alive: 2 requests on 1 connection")
        else:
            ctx.bad("keep-alive", f"{st1},{b1!r} / {st2},{b2!r}")
    except Exception as exc:  # noqa: BLE001
        ctx.bad("keep-alive", exc)

    # 7. chunked 请求体（原始 socket）
    try:
        raw = (
            b"POST /echo HTTP/1.1\r\n"
            b"Host: 127.0.0.1\r\n"
            b"Transfer-Encoding: chunked\r\n"
            b"Connection: close\r\n\r\n"
            b"2\r\nhe\r\n3\r\nllo\r\n0\r\n\r\n"
        )
        st, _, body = raw_request(port, raw)
        if st == 200 and body == b"hello":
            ctx.ok("chunked POST /echo -> 200 decoded body")
        else:
            ctx.bad("chunked POST", f"status={st} body={body!r}")
    except Exception as exc:  # noqa: BLE001
        ctx.bad("chunked POST", exc)

    # 8. 并发 8 请求（有界工作池）
    results = [None] * 8

    def worker(i):
        try:
            results[i] = http_req(port, "GET", f"/hello/p{i}")
        except Exception as exc:  # noqa: BLE001
            results[i] = exc

    threads = [threading.Thread(target=worker, args=(i,)) for i in range(8)]
    for t in threads:
        t.start()
    for t in threads:
        t.join(timeout=CLIENT_TIMEOUT + 5)
    good = 0
    for i, item in enumerate(results):
        if isinstance(item, tuple) and item[0] == 200 and item[2] == f"p{i}".encode():
            good += 1
    if good == 8:
        ctx.ok("concurrent: 8/8 requests 200 with correct params")
    else:
        ctx.bad("concurrent", f"good={good}/8 results={results}")

    # 9. body 超限 1MiB+1 → 413（服务端可能提前 413+close，发送端 broken pipe 属预期）
    try:
        big = b"x" * (BODY_LIMIT + 1)
        sock = socket.create_connection(("127.0.0.1", port), timeout=CLIENT_TIMEOUT)
        req = (
            b"POST /echo HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: "
            + str(len(big)).encode()
            + b"\r\nConnection: close\r\n\r\n"
            + big
        )
        try:
            sock.sendall(req)
        except (BrokenPipeError, ConnectionResetError):
            pass
        head, _rest = read_http_response(sock)
        sock.close()
        st = int(head.split(" ")[1]) if " " in head else 0
        if st == 413:
            ctx.ok("body 1MiB+1 -> 413")
        else:
            ctx.bad("body 1MiB+1 -> 413", f"status={st}")
    except Exception as exc:  # noqa: BLE001
        ctx.bad("body 1MiB+1 -> 413", exc)

    # 10. 坏请求行 → 400 / 连接关闭
    try:
        st, _, _ = raw_request(port, b"GARBAGE\r\n\r\n")
        if st in (400, 0):
            ctx.ok("malformed request -> 400/close")
        else:
            ctx.bad("malformed request", f"status={st}")
    except Exception as exc:  # noqa: BLE001
        ctx.ok("malformed request -> connection closed")  # close 也是可接受行为
        _ = exc

    # 11. HEAD：状态 200 且无 body
    try:
        sock = socket.create_connection(("127.0.0.1", port), timeout=CLIENT_TIMEOUT)
        sock.sendall(b"HEAD / HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n")
        head, rest = read_http_response(sock)
        sock.close()
        st = int(head.split(" ")[1]) if " " in head else 0
        if st == 200 and rest == b"":
            ctx.ok("HEAD / -> 200 without body")
        else:
            ctx.bad("HEAD /", f"status={st} rest={rest[:40]!r}")
    except Exception as exc:  # noqa: BLE001
        ctx.bad("HEAD /", exc)


def iteration(index, bins):
    print(f"--- iteration {index + 1}/{ITERATIONS} ---", flush=True)
    ctx = Ctx()
    proc, port = start_server(bins["server"])
    ctx.server_proc = proc
    try:
        test_http_suite(ctx, port)
    finally:
        rc, err = stop_server(proc)
        ctx.server_proc = None
        if rc == 0 and wait_port_free(port):
            ctx.ok("SIGTERM graceful exit (rc=0, port released)")
        else:
            ctx.bad("SIGTERM graceful exit", f"rc={rc} port_free={wait_port_free(port)}\nstderr tail:\n{err[-1500:]}")
    # scope 取消退出路径（独立进程）
    try:
        sproc, sport = start_server(bins["scope"], label="scope")
        # 该请求用 Connection: close，避免 worker 持有 keep-alive 连接拖慢优雅停止。
        st, _, body = http_req(sport, "GET", "/", headers={"Connection": "close"})
        try:
            out, err = sproc.communicate(timeout=10)
        except subprocess.TimeoutExpired:
            sproc.kill()
            out, err = sproc.communicate()
            raise RuntimeError("scope shutdown did not exit within 10s")
        if sproc.returncode == 0 and "cancelled_exit=0" in out:
            ctx.ok("scope cancel shutdown -> exit 0")
        else:
            ctx.bad("scope cancel shutdown", f"rc={sproc.returncode} out={out[-500:]!r} err={err[-800:]!r}")
    except Exception as exc:  # noqa: BLE001
        ctx.bad("scope cancel shutdown", exc)
    return ctx


def main() -> int:
    started = time.time()
    print("== Z HTTP/1.1 server e2e (RFC-0011) ==", flush=True)
    try:
        bins = build()
    except Blocked as exc:
        print("http tests: BLOCKED (no fake results)")
        print(str(exc)[-5000:])
        return 2

    total_pass = 0
    total_fail = 0
    # 并存验证（E0607 放宽为错误集内唯一）：std.http 与 std.channel 同一程序 import。
    try:
        proc = run([bins["coexist"]], 30, "run coexist")
        if proc.returncode == 0 and "coexist_ok channel=7 routes=2" in proc.stdout:
            total_pass += 1
            print("ok   coexist: import std.http + std.channel (E0607 per-set, symbols prefixed)", flush=True)
        else:
            total_fail += 1
            print(f"FAIL coexist: rc={proc.returncode} out={proc.stdout!r} err={proc.stderr[-800:]!r}", flush=True)
    except Exception as exc:  # noqa: BLE001
        total_fail += 1
        print(f"FAIL coexist: {exc}", flush=True)

    for i in range(ITERATIONS):
        try:
            ctx = iteration(i, bins)
        except Blocked as exc:
            print("http tests: BLOCKED (no fake results)")
            print(str(exc)[-5000:])
            return 2
        total_pass += ctx.passed
        total_fail += ctx.failed
        print(f"iteration {i + 1}: {ctx.passed} passed, {ctx.failed} failed", flush=True)
        if ctx.failed:
            print("http tests: FAIL (stopping after first failing iteration)", flush=True)
            return 1

    elapsed = time.time() - started
    print("")
    print(
        f"http tests: {total_pass} passed, {total_fail} failed "
        f"across {ITERATIONS} iterations + coexist check ({elapsed:.2f}s)"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
