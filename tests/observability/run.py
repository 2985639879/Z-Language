#!/usr/bin/env python3
"""M2-11 observability e2e (RFC-0012).

Starts tests/observability/server_main.z (port 0), then asserts:
  * / 200 for 5 requests; x-request-id response headers are present and distinct;
  * logfmt lines on stderr contain level=info, msg=, request_id=, path=;
  * /metrics returns Prometheus text: "# TYPE", http_requests_total (>=5),
    http_request_duration_ns_count, *_bucket{le=...};
  * incoming `x-request-id: abc123` is propagated/echoed;
Runs 3 iterations. Loopback only; bounded timeouts; BLOCKED exit 2 if the server
cannot be built/started (compiler/runtime feature missing) with no fake results.
"""

import os
import re
import subprocess
import sys
import tempfile
import time
import http.client

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SRC = os.path.join(ROOT, "tests", "observability", "server_main.z")
TMP = tempfile.mkdtemp(prefix="z-obs-e2e.")
BIN = os.path.join(TMP, "server_main")
CLIENT_TIMEOUT = 10.0
ITERATIONS = 3


class Blocked(Exception):
    pass


def run(cmd, timeout, what):
    try:
        return subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired as exc:
        raise Blocked(f"{what}: timeout") from exc


def build():
    proc = run(["./z", "build", SRC, "-o", BIN], 300, "build observability server")
    if proc.returncode != 0:
        raise Blocked("build failed:\n" + (proc.stdout + proc.stderr).strip()[-4000:])


def start():
    stderr_path = os.path.join(TMP, "server.stderr")
    stderr_file = open(stderr_path, "w", encoding="utf-8")
    proc = subprocess.Popen(
        [BIN], cwd=ROOT, stdout=subprocess.PIPE, stderr=stderr_file, text=True, bufsize=1
    )
    deadline = time.time() + 10
    while time.time() < deadline:
        line = proc.stdout.readline()
        if line.startswith("PORT="):
            return proc, int(line.strip().split("=", 1)[1]), stderr_path, stderr_file
        if proc.poll() is not None:
            stderr_file.close()
            raise Blocked("server exited before PORT")
    proc.kill()
    stderr_file.close()
    raise Blocked("no PORT line")


def get(port, path, headers=None):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=CLIENT_TIMEOUT)
    try:
        conn.request("GET", path, headers=headers or {})
        resp = conn.getresponse()
        body = resp.read()
        return resp.status, dict(resp.getheaders()), body
    finally:
        conn.close()


def post(port, path, body, headers=None):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=CLIENT_TIMEOUT)
    try:
        h = {"Content-Type": "text/plain"}
        if headers:
            h.update(headers)
        conn.request("POST", path, body=body, headers=h)
        resp = conn.getresponse()
        return resp.status, dict(resp.getheaders()), resp.read()
    finally:
        conn.close()


def parse_counter(text, name):
    m = re.search(rf"^{re.escape(name)} (\d+)$", text, re.M)
    return int(m.group(1)) if m else -1


def iteration(index):
    proc, port, stderr_path, stderr_file = start()
    passed = 0
    failed = 0

    def ok(name):
        nonlocal passed
        passed += 1
        print(f"ok   {name}", flush=True)

    def bad(name, detail=""):
        nonlocal failed
        failed += 1
        print(f"FAIL {name}: {detail}" if detail else f"FAIL {name}", flush=True)

    try:
        ids = []
        all_ok = True
        for i in range(5):
            st, hdrs, body = get(port, "/")
            if st != 200 or body != b"ok":
                all_ok = False
            ids.append(hdrs.get("x-request-id", ""))
        if all_ok:
            ok("5x GET / -> 200 body ok")
        else:
            bad("5x GET /", "non-200/body mismatch")
        if all(x != "" for x in ids) and len(set(ids)) == 5:
            ok("x-request-id present and distinct (5/5)")
        else:
            bad("x-request-id distinct", f"ids={ids}")

        st, hdrs, body = get(port, "/", headers={"x-request-id": "abc123"})
        if st == 200 and hdrs.get("x-request-id") == "abc123":
            ok("incoming x-request-id propagated/echoed")
        else:
            bad("incoming x-request-id", f"status={st} headers={hdrs}")

        st, hdrs, body = get(port, "/metrics")
        text = body.decode("utf-8", "replace")
        count = parse_counter(text, "http_requests_total")
        lcount = parse_counter(text, 'http_requests_by_method_total{method="GET"}')
        m = re.search(r'^http_requests_multi_total\{method="GET",route="/"\} (\d+)$', text, re.M)
        mcount = int(m.group(1)) if m else -1
        checks = [
            ("# TYPE" in text, "TYPE line"),
            ("http_requests_total" in text and count >= 6, f"counter >=6 (got {count})"),
            ("http_request_duration_ns_count" in text, "histogram _count"),
            ("_bucket{le=" in text, "histogram buckets"),
            (lcount >= 1, f"labeled counter http_requests_by_method_total{{method=GET}} >=1 (got {lcount})"),
            ('http_request_duration_by_route_count{route="/"}' in text, "labeled histogram count line"),
            (mcount >= 6, f"multi-label counter http_requests_multi_total{{method=GET,route=/}} >=6 (got {mcount})"),
        ]
        if st == 200 and all(c[0] for c in checks):
            ok("/metrics Prometheus text (TYPE/counter>=6/histogram)")
        else:
            bad("/metrics", f"status={st} failed=" + ", ".join(c[1] for c in checks if not c[0]) + f" body[:200]={text[:200]!r}")

        # M3-38 §10.7: remote dynamic sampling admin endpoint.
        st, _, body = get(port, "/admin/sampling/status")
        before = body.decode("utf-8", "replace")
        st_app, _, body_app = post(port, "/admin/sampling", "ratio=1/10")
        st_bad, _, body_bad = post(port, "/admin/sampling", "")
        st2, _, body2 = get(port, "/admin/sampling/status")
        after = body2.decode("utf-8", "replace")
        checks2 = [
            (st == 200 and "sampling=" in before, f"status before ({before!r})"),
            (st_app == 200 and body_app == b"applied", f"apply ratio=1/10 -> 200 applied ({st_app}/{body_app!r})"),
            (st_bad == 400, f"empty payload -> 400 ({st_bad})"),
            ("sampling=1/10" in after, f"status reflects 1/10 ({after!r})"),
            ("updates=1" in after, f"updates counter 1 ({after!r})"),
            ("rejected=1" in after, f"rejected counter 1 ({after!r})"),
        ]
        if all(c[0] for c in checks2):
            ok("remote dynamic sampling (apply/status/reject counters)")
        else:
            bad("remote dynamic sampling",
                "failed=" + ", ".join(c[1] for c in checks2 if not c[0]))

        # stderr logs (give server a moment; logs are written synchronously per request)
        time.sleep(0.2)
        stderr_file.flush()
        logs = open(stderr_path, encoding="utf-8", errors="replace").read()
        need = ["level=info", "msg=", "request_id=", "path="]
        if all(x in logs for x in need):
            ok("stderr logfmt lines (level/msg/request_id/path)")
        else:
            bad("stderr logs", f"missing={[x for x in need if x not in logs]} tail={logs[-500:]!r}")
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
        stderr_file.close()
        rc = proc.returncode
        if rc == 0:
            ok("SIGTERM graceful exit (rc=0)")
        else:
            bad("SIGTERM graceful exit", f"rc={rc}")
    return passed, failed


def main() -> int:
    print("== Z observability e2e (RFC-0012) ==", flush=True)
    try:
        build()
    except Blocked as exc:
        print("observability tests: BLOCKED (no fake results)")
        print(str(exc)[-5000:])
        return 2
    total_pass = 0
    total_fail = 0
    for i in range(ITERATIONS):
        p, f = iteration(i)
        total_pass += p
        total_fail += f
        print(f"iteration {i + 1}: {p} passed, {f} failed", flush=True)
        if f:
            print("observability tests: FAIL", flush=True)
            return 1
    print("")
    print(f"observability tests: {total_pass} passed, {total_fail} failed across {ITERATIONS} iterations")
    return 0


if __name__ == "__main__":
    sys.exit(main())
