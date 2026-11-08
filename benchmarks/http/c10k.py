#!/usr/bin/env python3
"""M3-13 C10K keep-alive probe (honest measurement).

Single-threaded, non-blocking asyncio/selector client: establishes N concurrent
keep-alive HTTP connections (no 10k threads), sends one `GET /` per connection,
keeps them open until all responses are received, then checks that the server is
still alive. Batched connection establishment with bounded retry/backoff avoids
client-side thundering-herd failures. NOFILE is raised automatically.

Reports ok/fail/timeout, connect/request wall time, request-latency
p50/p95/p99, and server_alive; writes benchmarks/http/c10k.md.
Exit 1 if any connection/request failed or the server was not alive at the end.
"""

import argparse
import asyncio
import json
import os
import platform
import resource
import sys
import time

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
MD_PATH = os.path.join(ROOT, "benchmarks", "http", "c10k.md")
DEFAULT_BODY = "hello from z"


def percentile(xs, p):
    if not xs:
        return 0.0
    ys = sorted(xs)
    k = int(round((len(ys) - 1) * p))
    return ys[k]


def mem_available_kb():
    try:
        with open("/proc/meminfo", encoding="utf-8") as f:
            for line in f:
                if line.startswith("MemAvailable:"):
                    return int(line.split()[1])
    except OSError:
        pass
    return None


def raise_nofile(needed):
    try:
        soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
        want = min(hard if hard != resource.RLIM_INFINITY else 10**9, max(soft, needed))
        if want > soft:
            resource.setrlimit(resource.RLIMIT_NOFILE, (want, hard))
        return resource.getrlimit(resource.RLIMIT_NOFILE)
    except (ValueError, OSError):
        return resource.getrlimit(resource.RLIMIT_NOFILE)


async def connect_one(host, port, connect_timeout, retries, retry_base):
    """Return (reader, writer) or raise the last exception after retries."""
    last = None
    for attempt in range(retries + 1):
        try:
            return await asyncio.wait_for(
                asyncio.open_connection(host, port), timeout=connect_timeout
            )
        except asyncio.TimeoutError as e:
            last = e
        except OSError as e:
            last = e
        if attempt < retries:
            await asyncio.sleep(retry_base * (2 ** attempt))
    raise last if last is not None else RuntimeError("connect failed")


async def read_response(reader, timeout):
    status_line = await asyncio.wait_for(reader.readline(), timeout=timeout)
    if not status_line.startswith(b"HTTP/"):
        raise ValueError(f"bad status line: {status_line[:80]!r}")
    status = int(status_line.split(b" ", 2)[1])
    headers = {}
    while True:
        line = await asyncio.wait_for(reader.readline(), timeout=timeout)
        if line in (b"\r\n", b"\n", b""):
            break
        key, _, value = line.partition(b":")
        headers[key.strip().lower()] = value.strip()
    body = b""
    if b"content-length" in headers:
        n = int(headers[b"content-length"])
        body = await asyncio.wait_for(reader.readexactly(n), timeout=timeout)
    return status, headers, body


def request_bytes(host, port, path, keep_alive=True):
    conn = "keep-alive" if keep_alive else "close"
    return (
        f"GET {path} HTTP/1.1\r\n"
        f"Host: {host}:{port}\r\n"
        f"Connection: {conn}\r\n"
        f"User-Agent: z-c10k-probe/1\r\n"
        f"\r\n"
    ).encode()


async def probe(args):
    host, port = args.host, args.port
    total = args.connections
    opened = []
    connect_times = []
    request_times = []
    ok = fail = timeout = 0
    errors = []

    async def connect_batch(start, end):
        nonlocal fail, timeout
        tasks = [
            asyncio.create_task(
                connect_one(host, port, args.connect_timeout, args.retries, args.retry_base)
            )
            for _ in range(start, end)
        ]
        results = await asyncio.gather(*tasks, return_exceptions=True)
        for res in results:
            if isinstance(res, BaseException):
                fail += 1
                if isinstance(res, asyncio.TimeoutError):
                    timeout += 1
                if len(errors) < 5:
                    errors.append(f"connect: {type(res).__name__}: {res}")
                continue
            reader, writer = res
            opened.append((reader, writer))
            connect_times.append(0.0)

    t0 = time.perf_counter()
    for start in range(0, total, args.batch):
        end = min(start + args.batch, total)
        await connect_batch(start, end)
        if end < total:
            await asyncio.sleep(args.batch_delay)
    connect_wall = time.perf_counter() - t0

    req = request_bytes(host, port, args.path)
    expected = args.expect_body.encode()

    async def request_one(pair):
        nonlocal fail, timeout
        reader, writer = pair
        start = time.perf_counter()
        try:
            writer.write(req)
            await asyncio.wait_for(writer.drain(), timeout=args.request_timeout)
            status, _headers, body = await read_response(reader, args.request_timeout)
            if status != 200:
                raise ValueError(f"status {status}")
            if expected and body != expected:
                raise ValueError(f"body mismatch: {body[:80]!r}")
            request_times.append(time.perf_counter() - start)
            return True
        except asyncio.TimeoutError:
            timeout += 1
            fail += 1
            if len(errors) < 5:
                errors.append("request: timeout")
            return False
        except Exception as e:  # noqa: BLE001 - probe records any client error
            fail += 1
            if len(errors) < 5:
                errors.append(f"request: {type(e).__name__}: {e}")
            return False

    async def request_conn(pair):
        """Sequential keep-alive GETs on one established connection."""
        nonlocal fail
        successes = 0
        for i in range(args.requests_per_conn):
            if await request_one(pair):
                successes += 1
                continue
            # Connection is unusable; count the remaining expected requests as
            # failed too (so requested/ok/fail add up honestly).
            fail += max(0, args.requests_per_conn - i - 1)
            break
        return successes

    # Keep all connections open, but pace request batches so the server's
    # bounded worker/request queue is not flooded (10k simultaneous GETs would
    # otherwise get honest 503 backpressure). C10K is about 10k live keep-alive
    # connections, not 10k simultaneous in-flight requests.
    r0 = time.perf_counter()
    ok = 0
    for start in range(0, len(opened), args.request_batch):
        chunk = opened[start:start + args.request_batch]
        batch_ok = await asyncio.gather(
            *[asyncio.create_task(request_conn(pair)) for pair in chunk]
        )
        ok += sum(batch_ok)
        if start + args.request_batch < len(opened):
            await asyncio.sleep(args.request_batch_delay)
    request_wall = time.perf_counter() - r0

    for _reader, writer in opened:
        try:
            writer.close()
        except Exception:  # noqa: BLE001
            pass
    if opened:
        await asyncio.sleep(0)

    # Liveness probe on a fresh connection after the burst.
    server_alive = False
    try:
        reader, writer = await connect_one(host, port, args.connect_timeout, args.retries, args.retry_base)
        writer.write(req)
        await asyncio.wait_for(writer.drain(), timeout=args.request_timeout)
        status, _headers, body = await read_response(reader, args.request_timeout)
        server_alive = status == 200 and (not expected or body == expected)
        writer.close()
    except Exception:  # noqa: BLE001
        server_alive = False

    return {
        "requests_requested": args.connections * args.requests_per_conn,
        "ok": ok,
        "fail": fail,
        "timeout": timeout,
        "connect_wall_s": round(connect_wall, 3),
        "request_wall_s": round(request_wall, 3),
        "total_wall_s": round(time.perf_counter() - t0, 3),
        "p50_ms": round(percentile(request_times, 0.50) * 1000, 2),
        "p95_ms": round(percentile(request_times, 0.95) * 1000, 2),
        "p99_ms": round(percentile(request_times, 0.99) * 1000, 2),
        "server_alive": server_alive,
        "errors": errors,
        "opened": len(opened),
    }


def write_markdown(args, stats, nofile_before, nofile_after, mem_kb):
    now = time.strftime("%Y-%m-%d %H:%M:%S %Z", time.localtime())
    server_env = {
        "ZRT_HTTP_WORKERS": os.environ.get("ZRT_HTTP_WORKERS", "(constructor default: 4)"),
        "ZRT_HTTP_MAX_CONNS": os.environ.get("ZRT_HTTP_MAX_CONNS", "(runtime default: 4096)"),
        "ZRT_HTTP_REACTORS": os.environ.get("ZRT_HTTP_REACTORS", "1"),
        "ZRT_HTTP_IDLE_MS": os.environ.get("ZRT_HTTP_IDLE_MS", "(runtime default: 5000)"),
        "server_mode": os.environ.get("C10K_SERVER_MODE", "ReleaseSafe"),
    }
    verdict = "PASS" if stats["fail"] == 0 and stats["server_alive"] else "FAIL"
    lines = [
        "# C10K keep-alive probe (M3-13)",
        "",
        f"Generated: {now}",
        "",
        "## Run configuration",
        "",
        f"- connections: {args.connections}" + (" (--quick)" if args.quick else ""),
        f"- target: http://{args.host}:{args.port}{args.path} (keep-alive GET)",
        f"- requests per connection: {args.requests_per_conn}",
        f"- expected body: {args.expect_body!r} (HTTP 200 asserted)",
        "- client: single-threaded asyncio/selector, non-blocking; no client threads",
        f"- connect batch: {args.batch}, delay: {args.batch_delay}s; request batch: "
        f"{args.request_batch}, delay: {args.request_batch_delay}s",
        f"- connect timeout: {args.connect_timeout}s, request timeout: {args.request_timeout}s, retries: {args.retries}",
        "",
        "## Server",
        "",
        "| setting | value |",
        "|---|---|",
    ]
    for k, v in server_env.items():
        lines.append(f"| {k} | `{v}` |")
    lines += [
        "",
        "## Machine",
        "",
        f"- platform: `{platform.platform()}`",
        f"- kernel: `{platform.release()}`",
        f"- python: `{sys.version.split()[0]}`",
        f"- cpu_count: {os.cpu_count()}",
        f"- MemAvailable: {mem_kb if mem_kb is not None else 'n/a'} kB",
        f"- RLIMIT_NOFILE: before={nofile_before}, after={nofile_after}",
        "",
        "## Results",
        "",
        f"**Verdict: {verdict}**",
        "",
        "| metric | value |",
        "|---|---|",
        f"| connections requested | {args.connections} |",
        f"| connections opened | {stats['opened']} |",
        f"| requests requested | {stats['requests_requested']} |",
        f"| ok (200 + body) | {stats['ok']} |",
        f"| fail | {stats['fail']} |",
        f"| timeout | {stats['timeout']} |",
        f"| connect wall | {stats['connect_wall_s']} s |",
        f"| request wall | {stats['request_wall_s']} s |",
        f"| total wall | {stats['total_wall_s']} s |",
        f"| request latency p50 | {stats['p50_ms']} ms |",
        f"| request latency p95 | {stats['p95_ms']} ms |",
        f"| request latency p99 | {stats['p99_ms']} ms |",
        f"| server_alive after burst | {stats['server_alive']} |",
        "",
    ]
    if stats["errors"]:
        lines += ["## First errors", "", "```"]
        lines += stats["errors"]
        lines += ["```", ""]
    lines += [
        "> Note: machine numbers are honest local-loopback measurements, not a CI gate;",
        "> C10K capacity depends on server fd/memory limits and is verified separately by",
        "> runtime/test_zrt_http*.c. This probe only fails on client-observed errors.",
        "",
    ]
    with open(MD_PATH, "w", encoding="utf-8") as f:
        f.write("\n".join(lines))


def main():
    ap = argparse.ArgumentParser(description="C10K keep-alive probe (single-threaded asyncio)")
    ap.add_argument("--connections", type=int, default=None, help="default: 10000 (2000 with --quick)")
    ap.add_argument("--quick", action="store_true", help="use 2000 connections")
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", "--server-port", dest="port", type=int, required=True,
                    help="existing server port (run_c10k.sh launches the server)")
    ap.add_argument("--requests-per-conn", type=int, default=4)
    ap.add_argument("--path", default="/")
    ap.add_argument("--batch", type=int, default=500)
    ap.add_argument("--batch-delay", type=float, default=0.02)
    ap.add_argument("--request-batch", type=int, default=200)
    ap.add_argument("--request-batch-delay", type=float, default=0.005)
    ap.add_argument("--connect-timeout", type=float, default=5.0)
    ap.add_argument("--request-timeout", type=float, default=5.0)
    ap.add_argument("--retries", type=int, default=2)
    ap.add_argument("--retry-base", type=float, default=0.05)
    ap.add_argument("--expect-body", default=DEFAULT_BODY)
    args = ap.parse_args()
    if args.connections is None:
        args.connections = 2000 if args.quick else 10000
    args.quick = args.quick and args.connections <= 2000

    needed = args.connections * 2 + 1024
    before = resource.getrlimit(resource.RLIMIT_NOFILE)
    after = raise_nofile(needed)
    mem_kb = mem_available_kb()

    print(f"c10k: {args.connections} keep-alive connections -> {args.host}:{args.port}{args.path}")
    print(f"c10k: RLIMIT_NOFILE {before} -> {after} (needed {needed})")
    stats = asyncio.run(probe(args))
    write_markdown(args, stats, before, after, mem_kb)

    print(json.dumps(stats, indent=2))
    print(f"c10k: wrote {os.path.relpath(MD_PATH, ROOT)}")
    if stats["fail"] > 0 or not stats["server_alive"]:
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
