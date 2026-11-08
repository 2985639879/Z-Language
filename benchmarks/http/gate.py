#!/usr/bin/env python3
"""M3-5 §10.6 high-concurrency gate: keepalive 500 connections, workers=4.

Runs benchmarks/http/client_many.py in keepalive mode and asserts:
  * fail == 0 and timeout == 0
  * server_still_alive
  * p99 <= --p99-ms (default 50ms, configurable/env GATE_P99_MS)

Outputs real p50/p95/p99; exit 0 = PASS, 1 = threshold failure, 2 = BLOCKED
(missing python/probe environment/build failure; no fabricated metrics).

Usage:
  python3 benchmarks/http/gate.py
  python3 benchmarks/http/gate.py --connections 500 --threads 50 --workers 4 \
      --per-conn 10 --p99-ms 50
"""

import argparse
import json
import os
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
CLIENT = os.path.join(ROOT, "benchmarks", "http", "client_many.py")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--connections", type=int, default=500)
    ap.add_argument("--threads", type=int, default=50)
    ap.add_argument("--workers", type=int, default=4)
    ap.add_argument("--per-conn", type=int, default=10)
    ap.add_argument("--timeout", type=float, default=5.0)
    ap.add_argument("--p99-ms", type=float,
                    default=float(os.environ.get("GATE_P99_MS", "50")))
    ap.add_argument("--probe-timeout", type=float, default=300.0)
    args = ap.parse_args()

    cmd = [
        sys.executable, CLIENT,
        "--connections", str(args.connections),
        "--threads", str(args.threads),
        "--workers", str(args.workers),
        "--mode", "keepalive",
        "--requests-per-conn", str(args.per_conn),
        "--timeout", str(args.timeout),
        "--json",
    ]
    try:
        p = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True,
                           timeout=args.probe_timeout)
    except subprocess.TimeoutExpired:
        print(f"gate: BLOCKED (probe timed out after {args.probe_timeout:.0f}s)")
        return 2
    except OSError as e:
        print(f"gate: BLOCKED (cannot run probe: {e})")
        return 2

    if p.returncode != 0:
        print(f"gate: BLOCKED (probe failed rc={p.returncode})")
        tail = "\n".join((p.stdout + p.stderr).strip().splitlines()[-15:])
        print(tail)
        return 2

    data = None
    for line in reversed(p.stdout.strip().splitlines()):
        line = line.strip()
        if line.startswith("{"):
            try:
                data = json.loads(line)
                break
            except json.JSONDecodeError:
                continue
    if data is None:
        print("gate: BLOCKED (probe produced no JSON metrics)")
        print(p.stdout[-1000:])
        return 2

    p50 = data.get("p50", 0.0) * 1000.0
    p95 = data.get("p95", 0.0) * 1000.0
    p99 = data.get("p99", 0.0) * 1000.0
    print(f"mode={data.get('mode')} connections={data.get('connections')} "
          f"threads={data.get('threads')} workers={data.get('workers')} "
          f"per_conn={data.get('per_conn')} requests={data.get('requests')} "
          f"ok={data.get('ok')} fail={data.get('fail')} timeout={data.get('timeout')} "
          f"wall={data.get('wall', 0.0):.3f}s server_alive={data.get('server_alive')}")
    print(f"p50={p50:.1f}ms p95={p95:.1f}ms p99={p99:.1f}ms (threshold p99 <= {args.p99_ms:.0f}ms)")

    failures = []
    if data.get("fail", 1) != 0:
        failures.append(f"fail={data.get('fail')} != 0")
    if data.get("timeout", 1) != 0:
        failures.append(f"timeout={data.get('timeout')} != 0")
    if not data.get("server_alive"):
        failures.append("server not alive after probe")
    if p99 > args.p99_ms:
        failures.append(f"p99 {p99:.1f}ms > {args.p99_ms:.0f}ms")

    if failures:
        print("GATE FAIL: " + "; ".join(failures))
        return 1
    print("GATE PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
