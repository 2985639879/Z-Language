#!/usr/bin/env python3
"""M2-27 C10K concurrency probe (honest measurement, no gate).

Launches tests/http/server_main.z (or a temporary workers=<N> variant) and
measures many concurrent HTTP clients:

  * close mode:     one GET / per connection, `Connection: close`
  * keepalive mode: one connection with `--requests-per-conn` sequential GETs
  * reactor dimension (M3-5): --reactors N sets ZRT_HTTP_REACTORS for the
    server process (runtime clamps 1..8; default 1 = previous behaviour)

Reports success/fail/timeout counts, p50/p95/p99 latency, wall time, and server
liveness. No pass/fail threshold is applied: the blocking worker-pool server is
expected to fall far short of C10K (§10.2 M3).

Usage:
  python3 benchmarks/http/client_many.py --connections 1000 --threads 100 --workers 4 --mode close
  python3 benchmarks/http/client_many.py --connections 1000 --threads 100 --workers 32 --mode keepalive
"""

import argparse
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SERVER_SRC = os.path.join(ROOT, "tests", "http", "server_main.z")
Z = os.path.join(ROOT, "z")


def percentile(xs, p):
    if not xs:
        return 0.0
    ys = sorted(xs)
    k = int(round((len(ys) - 1) * p))
    return ys[k]


def build_server(tmp, workers):
    binpath = os.path.join(tmp, f"server_w{workers}")
    if workers == 4:
        src = SERVER_SRC
    else:
        with open(SERVER_SRC, encoding="utf-8") as f:
            text = f.read()
        old = 'new_server("127.0.0.1:0", 4, 64)'
        new = f'new_server("127.0.0.1:0", {workers}, 64)'
        if old not in text:
            raise RuntimeError("server_main.z worker constructor not found")
        src = os.path.join(tmp, f"server_w{workers}.z")
        with open(src, "w", encoding="utf-8") as f:
            f.write(text.replace(old, new))
    p = subprocess.run([Z, "build", src, "-o", binpath], cwd=ROOT,
                       capture_output=True, text=True, timeout=300)
    if p.returncode != 0:
        raise RuntimeError(f"server build failed (workers={workers}):\n{p.stdout[-2000:]}\n{p.stderr[-2000:]}")
    return binpath


def start_server(tmp, workers, reactors=1):
    binpath = build_server(tmp, workers)
    env = dict(os.environ)
    env["ZRT_HTTP_REACTORS"] = str(reactors)
    p = subprocess.Popen([binpath], cwd=ROOT, stdout=subprocess.PIPE,
                         stderr=subprocess.DEVNULL, text=True, env=env)
    port = None
    deadline = time.time() + 10
    while time.time() < deadline:
        line = p.stdout.readline()
        if not line:
            break
        if line.startswith("PORT="):
            port = int(line.strip().split("=", 1)[1])
            break
    if port is None:
        p.kill()
        raise RuntimeError("server did not print PORT=")
    return p, port


def read_response(sock):
    """Read one HTTP response; returns status code, raises on malformed."""
    buf = b""
    while b"\r\n\r\n" not in buf:
        chunk = sock.recv(4096)
        if not chunk:
            if not buf:
                raise ConnectionError("empty response")
            break
        buf += chunk
    head, _, rest = buf.partition(b"\r\n\r\n")
    lines = head.split(b"\r\n")
    if not lines or not lines[0].startswith(b"HTTP/"):
        raise ConnectionError("bad status line")
    status = int(lines[0].split()[1])
    clen = None
    for ln in lines[1:]:
        if ln.lower().startswith(b"content-length:"):
            clen = int(ln.split(b":", 1)[1].strip())
    if clen is not None:
        while len(rest) < clen:
            chunk = sock.recv(4096)
            if not chunk:
                break
            rest += chunk
    return status


def run_close(host, port, connections, threads, timeout):
    lat, fail, timeout_n, ok = [], [0], [0], [0]
    lock = threading.Lock()
    per = (connections + threads - 1) // threads

    def worker(n):
        local_lat, local_ok, local_fail, local_to = [], 0, 0, 0
        for _ in range(n):
            t0 = time.perf_counter()
            try:
                s = socket.create_connection((host, port), timeout=timeout)
                s.settimeout(timeout)
                req = ("GET / HTTP/1.1\r\nHost: %s:%d\r\nConnection: close\r\n\r\n" % (host, port)).encode()
                s.sendall(req)
                st = read_response(s)
                # drain until close
                try:
                    while s.recv(4096):
                        pass
                except OSError:
                    pass
                s.close()
                dt = time.perf_counter() - t0
                if st == 200:
                    local_ok += 1
                    local_lat.append(dt)
                else:
                    local_fail += 1
            except socket.timeout:
                local_to += 1
            except Exception:
                local_fail += 1
        with lock:
            lat.extend(local_lat)
            ok[0] += local_ok
            fail[0] += local_fail
            timeout_n[0] += local_to

    t0 = time.perf_counter()
    ts = [threading.Thread(target=worker, args=(per,)) for _ in range(threads)]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    wall = time.perf_counter() - t0
    return {"mode": "close", "connections": connections, "threads": threads,
            "ok": ok[0], "fail": fail[0], "timeout": timeout_n[0],
            "lat": lat, "wall": wall, "requests": connections}


def run_keepalive(host, port, connections, threads, per_conn, timeout):
    lat, fail, timeout_n, ok = [], [0], [0], [0]
    lock = threading.Lock()
    per = (connections + threads - 1) // threads

    def worker(n):
        local_lat, local_ok, local_fail, local_to = [], 0, 0, 0
        for _ in range(n):
            done = 0
            try:
                s = socket.create_connection((host, port), timeout=timeout)
                s.settimeout(timeout)
                for _r in range(per_conn):
                    t0 = time.perf_counter()
                    req = ("GET / HTTP/1.1\r\nHost: %s:%d\r\nConnection: keep-alive\r\n\r\n" % (host, port)).encode()
                    s.sendall(req)
                    st = read_response(s)
                    dt = time.perf_counter() - t0
                    done += 1
                    if st == 200:
                        local_ok += 1
                        local_lat.append(dt)
                    else:
                        local_fail += 1
                s.close()
            except socket.timeout:
                local_to += per_conn - done
            except Exception:
                local_fail += per_conn - done
        with lock:
            lat.extend(local_lat)
            ok[0] += local_ok
            fail[0] += local_fail
            timeout_n[0] += local_to

    t0 = time.perf_counter()
    ts = [threading.Thread(target=worker, args=(per,)) for _ in range(threads)]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    wall = time.perf_counter() - t0
    return {"mode": "keepalive", "connections": connections, "threads": threads,
            "per_conn": per_conn, "ok": ok[0], "fail": fail[0], "timeout": timeout_n[0],
            "lat": lat, "wall": wall, "requests": connections * per_conn}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--connections", type=int, default=1000)
    ap.add_argument("--threads", type=int, default=100)
    ap.add_argument("--workers", type=int, default=4)
    ap.add_argument("--reactors", type=int, default=1,
                    help="ZRT_HTTP_REACTORS for the server (runtime clamps 1..8)")
    ap.add_argument("--mode", choices=["close", "keepalive"], default="close")
    ap.add_argument("--requests-per-conn", type=int, default=10)
    ap.add_argument("--timeout", type=float, default=5.0)
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args()

    tmp = tempfile.mkdtemp(prefix="z-c10k-")
    srv = None
    try:
        srv, port = start_server(tmp, args.workers, args.reactors)
        if args.mode == "close":
            r = run_close("127.0.0.1", port, args.connections, args.threads, args.timeout)
        else:
            r = run_keepalive("127.0.0.1", port, args.connections, args.threads,
                              args.requests_per_conn, args.timeout)
        # server liveness after probe
        time.sleep(0.1)
        alive = srv.poll() is None
        r["workers"] = args.workers
        r["reactors"] = args.reactors
        r["server_alive"] = alive
        r["p50"] = percentile(r["lat"], 0.50)
        r["p95"] = percentile(r["lat"], 0.95)
        r["p99"] = percentile(r["lat"], 0.99)
        r["server_errors"] = "n/a (no /metrics endpoint)"
        del r["lat"]
        if args.json:
            print(json.dumps(r))
        else:
            print(f"mode={r['mode']} workers={r['workers']} reactors={r['reactors']} "
                  f"connections={r['connections']} requests={r['requests']} "
                  f"threads={r['threads']} wall={r['wall']:.3f}s")
            print(f"ok={r['ok']} fail={r['fail']} timeout={r['timeout']} "
                  f"p50={r['p50']*1000:.1f}ms p95={r['p95']*1000:.1f}ms p99={r['p99']*1000:.1f}ms "
                  f"server_alive={r['server_alive']} server_errors={r['server_errors']}")
    finally:
        if srv is not None and srv.poll() is None:
            srv.terminate()
            try:
                srv.wait(timeout=5)
            except subprocess.TimeoutExpired:
                srv.kill()
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    main()
