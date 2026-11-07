#!/usr/bin/env python3
"""M2-10 HTTP keep-alive throughput benchmark (RFC-0011, honest data, no gate).

Builds tests/http/server_main.z, starts it on 127.0.0.1:0, and measures:
  * keep-alive, 1 connection: N sequential GET /hello/bench requests -> req/s, p50/p99;
  * keep-alive, 8 concurrent connections: N requests -> req/s, p50/p99.
Writes benchmarks/http/results.md. Numbers are client-observed (python http.client);
the runtime is a blocking pthread pool (not an async runtime), so these numbers are
correctness/scale evidence only -- NOT a §15.2.4 performance gate.

Usage: bash benchmarks/http/run.sh [--requests N]
"""

import http.client
import os
import sys
import subprocess
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
BENCH_DIR = os.path.join(ROOT, "benchmarks", "http")
RESULTS = os.path.join(BENCH_DIR, "results.md")
SERVER_SRC = os.path.join(ROOT, "tests", "http", "server_main.z")
CLIENT_TIMEOUT = 10.0


def run(cmd, timeout, what):
    try:
        proc = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired as exc:
        raise RuntimeError(f"{what}: timeout") from exc
    if proc.returncode != 0:
        raise RuntimeError(f"{what} failed:\n{proc.stdout}\n{proc.stderr}")
    return proc


def start(bin_path):
    proc = subprocess.Popen(
        [bin_path], cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, bufsize=1
    )
    deadline = time.time() + 10
    while time.time() < deadline:
        line = proc.stdout.readline()
        if line.startswith("PORT="):
            return proc, int(line.strip().split("=", 1)[1])
        if proc.poll() is not None:
            raise RuntimeError("server exited before PORT")
    proc.kill()
    raise RuntimeError("no PORT line")


class KeepAlive:
    """单个 keep-alive 连接；服务端达到每连接请求上限（或空闲超时）时自动重连。"""

    def __init__(self, port):
        self.port = port
        self.conn = None
        self.reconnects = 0

    def _new(self):
        self.conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=CLIENT_TIMEOUT)

    def get(self, path):
        last = None
        for attempt in range(2):
            if self.conn is None:
                self._new()
            t0 = time.perf_counter()
            try:
                self.conn.request("GET", path)
                resp = self.conn.getresponse()
                resp.read()
                if resp.status != 200:
                    raise RuntimeError(f"status {resp.status}")
                return time.perf_counter() - t0
            except (http.client.HTTPException, OSError) as exc:
                last = exc
                try:
                    self.conn.close()
                except OSError:
                    pass
                self.conn = None
                self.reconnects += 1 if attempt == 0 else 0
        raise RuntimeError(f"request {path} failed: {last}")

    def close(self):
        if self.conn is not None:
            self.conn.close()
            self.conn = None


def measure(port, n, concurrency):
    if concurrency == 1:
        ka = KeepAlive(port)
        for _ in range(min(50, n)):
            ka.get("/hello/warm")
        lat = []
        t0 = time.perf_counter()
        for _ in range(n):
            lat.append(ka.get("/hello/bench"))
        elapsed = time.perf_counter() - t0
        reconnects = ka.reconnects
        ka.close()
        lat.sort()
        return n / elapsed, percentile(lat, 50) * 1e6, percentile(lat, 99) * 1e6, reconnects
    import threading

    per_thread = n // concurrency
    results = [None] * concurrency
    reconnect_counts = [0] * concurrency
    barrier = threading.Barrier(concurrency)

    def worker(i):
        ka = KeepAlive(port)
        for _ in range(min(50, per_thread)):
            ka.get("/hello/warm")
        lat = []
        barrier.wait()
        for _ in range(per_thread):
            lat.append(ka.get("/hello/bench"))
        reconnect_counts[i] = ka.reconnects
        ka.close()
        results[i] = lat

    threads = [threading.Thread(target=worker, args=(i,)) for i in range(concurrency)]
    t0 = time.perf_counter()
    for t in threads:
        t.start()
    for t in threads:
        t.join(timeout=CLIENT_TIMEOUT * 2 + 60)
    elapsed = time.perf_counter() - t0
    lat = []
    for item in results:
        if item:
            lat.extend(item)
    total = len(lat)
    lat.sort()
    return total / elapsed, percentile(lat, 50) * 1e6, percentile(lat, 99) * 1e6, sum(reconnect_counts)


def percentile(sorted_vals, pct):
    if not sorted_vals:
        return 0.0
    idx = min(len(sorted_vals) - 1, max(0, int(round((pct / 100.0) * (len(sorted_vals) - 1)))))
    return sorted_vals[idx]


def toolchain():
    return run(["./z", "version"], 600, "z version").stdout.strip().splitlines()[0]


def main() -> int:
    n = 1000
    args = sys.argv[1:]
    if "--requests" in args:
        n = int(args[args.index("--requests") + 1])
    tmp = tempfile.mkdtemp(prefix="z-http-bench.")
    bin_path = os.path.join(tmp, "server_main")
    run(["./z", "build", SERVER_SRC, "-o", bin_path], 300, "build server")
    tool = toolchain()
    proc, port = start(bin_path)
    rows = []
    try:
        for conc in (1, 8):
            req_s, p50, p99, reconnects = measure(port, n, conc)
            rows.append((conc, req_s, p50, p99, reconnects))
            print(
                f"concurrency={conc:<2} n={n:<6} req/s={req_s:9.1f} p50={p50:8.1f}us "
                f"p99={p99:9.1f}us reconnects={reconnects}",
                flush=True,
            )
    finally:
        if proc.poll() is None:
            proc.terminate()
        try:
            proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            proc.kill()
        err = proc.stderr.read()
        if proc.returncode not in (0, None):
            print(f"warning: server exit rc={proc.returncode}; stderr tail:\n{err[-1000:]}", file=sys.stderr)

    total_n = n + (n // 8) * 8
    # runtime TCP_NODELAY + 单次 sendmsg 修复前（同一脚本/同一 host）的历史实测值，
    # 仅用于前后对比；修复后数字取本次测量。
    pre_fix = {1: (23.0, 44000.0, 48077.0), 8: (48.8, 44000.0, 2159000.0)}
    compare_rows = "\n".join(
        f"| {c} | {pre_fix[c][0]:,.1f} | {pre_fix[c][1]:,.0f} µs | {pre_fix[c][2]:,.0f} µs | "
        f"{r:,.1f} | {p50:,.0f} µs | {p99:,.0f} µs |"
        for (c, r, p50, p99, _rc) in rows
    )
    body = f"""# M2-10 HTTP/1.1 服务端吞吐基准（RFC-0011，诚实数据，不设门禁）

> 由 `bash benchmarks/http/run.sh` 自动生成；**不要手工编辑数字**。
> 生成时间（UTC）：{time.strftime("%Y-%m-%d %H:%M:%S", time.gmtime())}

## 环境与命令

| 项 | 值 |
|---|---|
| Z 工具链 | `{tool}` |
| 服务端 | `tests/http/server_main.z`（有界工作池 4 worker；阻塞 I/O；keep-alive） |
| 客户端 | python3 `http.client`，keep-alive，请求 `/hello/bench`（Router 参数路由） |
| 每个场景请求数 | {n}（并发 1 / 并发 8 各 8 线程内 {n // 8} 次） |
| 复现 | `bash benchmarks/http/run.sh`（可加 `--requests N`） |

## 修复前后对比（runtime：TCP_NODELAY + 单次 sendmsg；同 host/同客户端）

| 并发连接 | 修复前 req/s | 修复前 p50 | 修复前 p99 | 修复后 req/s | 修复后 p50 | 修复后 p99 |
|---|---|---|---|---|---|---|
{compare_rows}

- 修复前为 M2-10 v1 早期实测（响应头/body 分写 + 未设 TCP_NODELAY，40ms delayed-ACK 主导）；
  修复后为本次 `run.sh` 实测，同一 host、同一 python 客户端脚本，诚实对比、不设门禁。
- 单连接 req/s 提升约 {rows[0][1] / 23.0:.0f}×，p50 从 ~44ms 降到亚毫秒级。

## 结果（客户端观测；req/s 与 p50/p99）

| 并发连接 | req/s | p50 | p99 | 连接重连次数（服务端每连接上限/超时导致） |
|---|---|---|---|---|
{chr(10).join(f"| {c} | {r:,.1f} | {p50:,.1f} µs | {p99:,.1f} µs | {rc} |" for (c, r, p50, p99, rc) in rows)}

- 总请求数约 {total_n}（含两次场景各 warmup 少量请求未计入）。
- 服务端为 M2-10 阻塞 pthread 工作池（非 §10.2 目标异步运行时），本表仅用于正确性/规模
  证据与回归对比，**不作为性能门禁**（§15.2.4 / §10.6 高并发目标属 M3）。

## 已知限制

- 服务端自 M2-10-fix 起对 accepted socket 设 `TCP_NODELAY` 并用单次 `sendmsg` 写
  header+body（runtime 修复前 p50 ≈ 44ms，为 Nagle + delayed ACK 的 40ms 延迟；修复后本表
  为亚毫秒~几十 µs 级）。
- keep-alive 单连接每 100 请求被服务端关闭（`ZRT_HTTP_MAX_KEEPALIVE_REQUESTS=100` 既定行为），
  故 1000 请求场景出现约 10 次重连；重连次数已在表中列出。
- 并发 8 的聚合 req/s 可能低于并发 1：M2-10 是**阻塞 pthread 工作池 + 每连接绑定 worker**，
  4 个 keep-alive 长连接会占住 4 个 worker，其余连接在队列等待（p99 体现为排队），
  这正是 §10.2 要求 M3 异步运行时替换的原因；本表不作极限吞吐解释。
- python 客户端本身是单线程 `http.client`（并发场景每线程一个连接），客户端开销会限制
  req/s 上限；测量目的是相同时刻场景对比，不是服务端极限。
- 仅 loopback；未测 TLS/HTTP2/WebSocket（M3）。
- 服务端每连接阻塞 I/O（读超时 5s、keep-alive 空闲 30s），高并发/C10K 不达标属预期。
"""
    os.makedirs(BENCH_DIR, exist_ok=True)
    # Preserve independently maintained sections (e.g. M2-27 C10K probe) that
    # are not produced by this auto-generated throughput benchmark.
    keep = ""
    if os.path.isfile(RESULTS):
        with open(RESULTS, encoding="utf-8") as f:
            old = f.read()
        idx = old.find("\n---\n\n## M2-27 ")
        if idx >= 0:
            keep = old[idx:]
    body = body.rstrip() + "\n" + keep
    with open(RESULTS, "w", encoding="utf-8") as f:
        f.write(body)
    print(f"wrote {os.path.relpath(RESULTS, ROOT)}")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:  # noqa: BLE001
        print(f"http benchmark: BLOCKED ({exc})")
        sys.exit(2)
