#!/usr/bin/env python3
"""OTLP trace stub: validates POST /v1/traces JSON (M2-26 e2e)."""
import json, re, sys
from http.server import BaseHTTPRequestHandler, HTTPServer

HEX = re.compile(r"^[0-9a-f]+$")

def validate(path, body):
    errors = []
    if path != "/v1/traces":
        errors.append(f"path={path}")
    try:
        o = json.loads(body)
    except Exception as e:
        return [f"json: {e}"]
    rs = o.get("resourceSpans")
    if not isinstance(rs, list) or len(rs) != 1:
        return ["resourceSpans"]
    r0 = rs[0]
    attrs = r0.get("resource", {}).get("attributes", [])
    svc = ""
    for a in attrs:
        if a.get("key") == "service.name":
            svc = a.get("value", {}).get("stringValue", "")
    if svc != "z-m2-26":
        errors.append(f"service={svc}")
    ss = r0.get("scopeSpans", [])
    if not ss:
        return errors + ["scopeSpans"]
    scope = ss[0].get("scope", {})
    if scope.get("name") != "z.std.trace" or scope.get("version") != "0.1.0":
        errors.append("scope")
    spans = ss[0].get("spans", [])
    if len(spans) != 2:
        errors.append(f"spans={len(spans)}")
    expect = [("GET /ok", "1", "1000", "2000", "1122334455667788"),
              ("POST /bad", "2", "3000", "4000", "99aabbccddeeff00")]
    seen_trace, seen_span = set(), set()
    for i, sp in enumerate(spans[:2]):
        name, code, start, end, req = expect[i]
        if sp.get("name") != name: errors.append(f"name{i}")
        if sp.get("kind") != 1: errors.append(f"kind{i}")
        if sp.get("startTimeUnixNano") != start: errors.append(f"start{i}")
        if sp.get("endTimeUnixNano") != end: errors.append(f"end{i}")
        if sp.get("status", {}).get("code") != int(code): errors.append(f"status{i}")
        tid = sp.get("traceId", ""); sid = sp.get("spanId", "")
        if len(tid) != 32 or not HEX.match(tid): errors.append(f"traceId{i}")
        if len(sid) != 16 or not HEX.match(sid): errors.append(f"spanId{i}")
        if tid in seen_trace: errors.append(f"dup traceId{i}")
        if sid in seen_span: errors.append(f"dup spanId{i}")
        seen_trace.add(tid); seen_span.add(sid)
        # traceId = request_id(16 hex) + service hash(16 hex)
        if tid[:16] != req: errors.append(f"traceReq{i}")
        at = sp.get("attributes", [])
        found = False
        for a in at:
            if a.get("key") == "request_id" and a.get("value", {}).get("stringValue") == req:
                found = True
        if not found: errors.append(f"attr{i}")
    return errors

class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass
    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(n).decode("utf-8", "replace")
        errors = validate(self.path, body)
        ok = len(errors) == 0
        print(f"stub_ok={'true' if ok else 'false'}", flush=True)
        for e in errors:
            print(f"stub_error={e}", flush=True)
        print(f"stub_body={body}", flush=True)
        code = 200 if ok else 400
        self.send_response(code)
        self.send_header("Content-Length", "0")
        self.end_headers()
    def do_GET(self):
        self.send_response(404); self.send_header("Content-Length", "0"); self.end_headers()

def main():
    srv = HTTPServer(("127.0.0.1", 0), H)
    print(f"PORT={srv.server_port}", flush=True)
    srv.serve_forever()

if __name__ == "__main__":
    main()
