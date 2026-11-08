#!/usr/bin/env python3
"""M3-7 OTLP logs e2e stub: two HTTP listeners.

  * OK port:  POST /v1/logs → 200 {"partialSuccess":{}} ; captures body
  * BAD port: any request   → 404 (real HTTP 404 status for ok-judgement test)

Prints "OK_PORT=<n> BAD_PORT=<n>" then serves until SIGTERM.
Capture file (argv capture path) records each request body as a JSON line.
"""

import json
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class OkHandler(BaseHTTPRequestHandler):
    capture = None

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length) if length else b""
        if self.capture:
            with open(self.capture, "ab") as f:
                f.write(body + b"\n")
        resp = b'{"partialSuccess":{}}'
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(resp)))
        self.end_headers()
        self.wfile.write(resp)

    def log_message(self, *a):
        pass


class BadHandler(BaseHTTPRequestHandler):
    def do_POST(self):
        self.send_response(404)
        self.send_header("Content-Length", "2")
        self.end_headers()
        self.wfile.write(b"{}")

    def log_message(self, *a):
        pass


def main():
    if len(sys.argv) != 2:
        print("usage: stub_server.py CAPTURE_FILE", file=sys.stderr)
        return 2
    OkHandler.capture = sys.argv[1]
    ok = ThreadingHTTPServer(("127.0.0.1", 0), OkHandler)
    bad = ThreadingHTTPServer(("127.0.0.1", 0), BadHandler)
    print(f"OK_PORT={ok.server_address[1]} BAD_PORT={bad.server_address[1]}", flush=True)
    t1 = threading.Thread(target=ok.serve_forever, daemon=True)
    t2 = threading.Thread(target=bad.serve_forever, daemon=True)
    t1.start()
    t2.start()
    t1.join()
    return 0


if __name__ == "__main__":
    sys.exit(main())
