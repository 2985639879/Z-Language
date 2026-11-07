#!/usr/bin/env python3
"""M2-23 local registry stub for `z pkg` registry e2e (stdlib only).

Protocol (JSON over HTTP; matches task-80 / RFC-0008 registry extension):

  PUT  /packages/<name>/<version>   store a published package JSON
                                    (optional `Authorization: Bearer <token>`)
  GET  /packages/<name>/<version>   fetch stored package JSON (404 if unknown)
  GET  /index/<name>                {"name": name, "versions": ["0.2.0", ...]}
  GET  /health                      200 {"status":"ok"}
  POST /_tamper                     test-only: mutate stored package content
                                    (mode=content|signature, name/version JSON body
                                     or query args) to exercise client-side
                                     sha256 / signature verification failure paths
  POST /_reset                      test-only: clear all stored packages

Requests are logged to stderr. SIGTERM/SIGINT -> clean exit 0. Port 0 = ephemeral;
prints `PORT=<n>` on stdout and flushes (test harness reads it).

The stub does NOT verify package signatures itself (verification is the client's
job); it only stores/returns JSON and can tamper with it for negative tests.
"""

import argparse
import base64
import json
import re
import signal
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PKG_RE = re.compile(r"^/packages/([A-Za-z0-9_.-]+)/([0-9A-Za-z.+-]+)$")
INDEX_RE = re.compile(r"^/index/([A-Za-z0-9_.-]+)$")


class Registry:
    def __init__(self, token, workdir):
        self.token = token
        self.workdir = workdir
        self.packages = {}  # (name, version) -> dict
        self.lock = threading.Lock()

    def put(self, name, version, body):
        with self.lock:
            self.packages[(name, version)] = body

    def get(self, name, version):
        with self.lock:
            return self.packages.get((name, version))

    def versions(self, name):
        with self.lock:
            vs = [v for (n, v) in self.packages if n == name]
        return sorted(vs)

    def reset(self):
        with self.lock:
            self.packages.clear()

    def tamper(self, name, version, mode):
        """Mutate stored JSON so the *client* detects content/signature mismatch.

        content:   flip one byte of the first base64 file body WITHOUT updating
                   sha256 -> client content-hash check must fail.
        signature: replace signature bytes (hex/base64) with garbage -> client
                   signature verification must fail (only if package is signed).
        """
        with self.lock:
            pkg = self.packages.get((name, version))
            if pkg is None:
                return False, "not found"
            files = pkg.get("files")
            if isinstance(files, list) and files:
                f = files[0]
                if mode == "content":
                    for key in ("content_b64", "content", "data", "base64"):
                        if isinstance(f.get(key), str) and f[key]:
                            raw = bytearray(base64.b64decode(f[key]))
                            if not raw:
                                return False, "empty file"
                            raw[0] ^= 0x5A
                            f[key] = base64.b64encode(bytes(raw)).decode()
                            # deliberately leave sha256 untouched -> mismatch
                            return True, "content tampered"
                if mode == "signature":
                    for key in ("signature", "sig"):
                        if key in pkg:
                            old = pkg[key]
                            if isinstance(old, str) and len(old) >= 8:
                                pkg[key] = ("00" * (len(old) // 2)) if all(
                                    c in "0123456789abcdefABCDEF" for c in old
                                ) else "AAAA" * 8
                                return True, "signature tampered"
                            pkg[key] = "AAAA" * 8
                            return True, "signature tampered"
                    # try nested signatures
                    for holder in ("package", "metadata"):
                        inner = pkg.get(holder)
                        if isinstance(inner, dict) and "signature" in inner:
                            inner["signature"] = "AAAA" * 8
                            return True, "signature tampered"
            return False, "no tamper target"


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    registry = None  # set in main()

    def log_message(self, fmt, *args):
        sys.stderr.write("registry: %s - %s\n" % (self.address_string(), fmt % args))

    def _send(self, code, obj):
        payload = json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def _read_body(self):
        n = int(self.headers.get("Content-Length", "0") or "0")
        if n <= 0:
            return b""
        return self.rfile.read(n)

    def _authorized(self):
        tok = self.registry.token
        if not tok:
            return True
        hdr = self.headers.get("Authorization", "")
        return hdr == "Bearer " + tok

    def do_PUT(self):
        m = PKG_RE.match(self.path)
        if not m:
            self._send(404, {"error": "not found"})
            return
        if not self._authorized():
            self._send(401, {"error": "unauthorized"})
            return
        try:
            body = json.loads(self._read_body() or b"{}")
        except Exception:
            self._send(400, {"error": "invalid json"})
            return
        if not isinstance(body, dict):
            self._send(400, {"error": "json object expected"})
            return
        name, version = m.group(1), m.group(2)
        body.setdefault("name", name)
        body.setdefault("version", version)
        self.registry.put(name, version, body)
        sys.stderr.write("registry: stored %s@%s (%d bytes)\n" % (name, version, len(json.dumps(body))))
        self._send(201, {"name": name, "version": version, "stored": True})

    def do_GET(self):
        if self.path == "/health":
            self._send(200, {"status": "ok"})
            return
        m = PKG_RE.match(self.path)
        if m:
            pkg = self.registry.get(m.group(1), m.group(2))
            if pkg is None:
                self._send(404, {"error": "package not found"})
            else:
                self._send(200, pkg)
            return
        m = INDEX_RE.match(self.path)
        if m:
            name = m.group(1)
            with self.registry.lock:
                names = sorted(v for (n, v) in self.registry.packages if n == name)
                entries = []
                for v in names:
                    doc = self.registry.packages[(name, v)]
                    entry = {"version": v}
                    if doc.get("yanked"):
                        entry["yanked"] = True
                    if "deprecated" in doc:
                        entry["deprecated"] = doc["deprecated"]
                    entries.append(entry)
            self._send(200, {"name": name, "versions": entries})
            return
        self._send(404, {"error": "not found"})

    def do_POST(self):
        m = re.match(r"^/packages/([A-Za-z0-9_.-]+)/([0-9A-Za-z.+-]+)/(yank|deprecate)$", self.path)
        if m:
            name, version, action = m.group(1), m.group(2), m.group(3)
            if not self._authorized():
                self._send(401, {"error": "unauthorized"})
                return
            try:
                body = json.loads(self._read_body() or b"{}")
            except Exception:
                body = {}
            with self.registry.lock:
                doc = self.registry.packages.get((name, version))
                if doc is None:
                    self._send(404, {"error": "package or version not found"})
                    return
                if action == "yank":
                    yanked = bool(body.get("yanked", True))
                    doc["yanked"] = yanked
                    msg = "yanked" if yanked else "unyanked"
                else:
                    message = body.get("message", "")
                    if message:
                        doc["deprecated"] = str(message)
                    else:
                        doc["deprecated"] = True
                    msg = "deprecated"
            sys.stderr.write("registry: %s %s@%s\n" % (msg, name, version))
            self._send(200, {"ok": True, "action": action, "name": name, "version": version})
            return
        if self.path == "/_reset":
            self._read_body()
            self.registry.reset()
            self._send(200, {"reset": True})
            return
        if self.path.startswith("/_tamper"):
            raw = self._read_body()
            try:
                body = json.loads(raw or b"{}")
            except Exception:
                body = {}
            mode = body.get("mode", "content")
            name = body.get("name")
            version = body.get("version")
            if not name:
                # fall back: tamper the only/first stored package
                with self.registry.lock:
                    keys = list(self.registry.packages)
                if keys:
                    name, version = keys[0]
            ok, msg = self.registry.tamper(name, version, mode) if name else (False, "no package")
            self._send(200 if ok else 404, {"tampered": ok, "mode": mode, "message": msg})
            return
        self._send(404, {"error": "not found"})


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=0)
    ap.add_argument("--token", default="", help="require Authorization: Bearer <token> for PUT")
    ap.add_argument("--keep", action="store_true", help="keep temp storage dir")
    args = ap.parse_args()

    workdir = tempfile.mkdtemp(prefix="z-registry.")
    Handler.registry = Registry(args.token, workdir)
    httpd = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    port = httpd.socket.getsockname()[1]
    print("PORT=%d" % port, flush=True)
    sys.stderr.write("registry: listening on 127.0.0.1:%d token=%s\n" % (port, "yes" if args.token else "no"))

    stop = threading.Event()

    def _term(signum, _frame):
        stop.set()
        threading.Thread(target=httpd.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, _term)
    signal.signal(signal.SIGINT, _term)
    try:
        httpd.serve_forever(poll_interval=0.05)
    finally:
        httpd.server_close()
        if not args.keep:
            import shutil

            shutil.rmtree(workdir, ignore_errors=True)
    sys.stderr.write("registry: stopped cleanly\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
