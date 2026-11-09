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

def validate_metrics(body):
    errors = []
    try:
        o = json.loads(body)
    except Exception as e:
        return [f"json: {e}"]
    rm = o.get("resourceMetrics")
    if not isinstance(rm, list) or len(rm) != 1:
        return ["resourceMetrics"]
    metrics = rm[0].get("scopeMetrics", [{}])[0].get("metrics", [])
    by_name = {}
    for m in metrics:
        by_name[m.get("name")] = m
    # labeled counter attributes
    c = by_name.get("http_requests_labels")
    if not c:
        errors.append("http_requests_labels")
    else:
        dp = c.get("sum", {}).get("dataPoints", [{}])[0]
        attrs = {a.get("key"): a.get("value", {}).get("stringValue") for a in dp.get("attributes", [])}
        if attrs.get("method") != "GET":
            errors.append(f"counter attrs={attrs}")
        if dp.get("asInt") != "3":
            errors.append(f"counter value={dp.get('asInt')}")
    # histogram exemplars（trace/span ids）
    ex = by_name.get("http_dur_ex")
    if not ex:
        errors.append("http_dur_ex")
    else:
        dp = ex.get("histogram", {}).get("dataPoints", [{}])[0]
        exs = dp.get("exemplars") or []
        if len(exs) != 1:
            errors.append(f"exemplars count={len(exs)}")
        else:
            e0 = exs[0]
            if e0.get("traceId") != "00112233445566778899aabbccddeeff":
                errors.append(f"exemplar traceId={e0.get('traceId')}")
            if e0.get("spanId") != "0102030405060708":
                errors.append(f"exemplar spanId={e0.get('spanId')}")
            if e0.get("asInt") != "1500":
                errors.append(f"exemplar value={e0.get('asInt')}")
    noex = by_name.get("http_dur_noex")
    if not noex:
        errors.append("http_dur_noex")
    else:
        dp = noex.get("histogram", {}).get("dataPoints", [{}])[0]
        if "exemplars" in dp:
            errors.append("plain histogram has exemplars")
    # multi-label counter attributes（2 个 label 全部输出）
    mm = by_name.get("http_requests_labels_multi")
    if not mm:
        errors.append("http_requests_labels_multi")
    else:
        dp = mm.get("sum", {}).get("dataPoints", [{}])[0]
        attrs = {a.get("key"): a.get("value", {}).get("stringValue") for a in dp.get("attributes", [])}
        if attrs.get("method") != "GET" or attrs.get("path") != "/x":
            errors.append(f"multi attrs={attrs}")
        if len(attrs) != 2:
            errors.append(f"multi attr count={len(attrs)}")
    # labeled gauge attributes
    g = by_name.get("queue_depth_labels")
    if not g:
        errors.append("queue_depth_labels")
    else:
        dp = g.get("gauge", {}).get("dataPoints", [{}])[0]
        attrs = {a.get("key"): a.get("value", {}).get("stringValue") for a in dp.get("attributes", [])}
        if attrs.get("worker") != "w1":
            errors.append(f"gauge attrs={attrs}")
    return errors


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass
    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(n).decode("utf-8", "replace")
        if self.path == "/v1/metrics":
            errors = validate_metrics(body)
            ok = len(errors) == 0
            print(f"stub_metrics_ok={'true' if ok else 'false'}", flush=True)
            for e in errors:
                print(f"stub_metrics_error={e}", flush=True)
            code = 200 if ok else 400
            self.send_response(code)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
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
