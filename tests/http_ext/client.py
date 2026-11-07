#!/usr/bin/env python3
"""M3-1 std.http_ext e2e client: asserts JSON/status/pagination/idempotency/health/CORS."""
import http.client
import json
import sys

PORT = int(sys.argv[1])
fails = []

def req(method, path, body=None, headers=None):
    c = http.client.HTTPConnection("127.0.0.1", PORT, timeout=5)
    c.request(method, path, body=body, headers=headers or {})
    r = c.getresponse()
    data = r.read()
    hs = {k.lower(): v for k, v in r.getheaders()}
    c.close()
    return r.status, hs, data

def check(name, cond, detail=""):
    if cond:
        print(f"ok   {name}")
    else:
        print(f"FAIL {name} {detail}")
        fails.append(name)

def jbody(data):
    return json.loads(data.decode())

# error JSON
st, hs, d = req("GET", "/err")
o = jbody(d)
check("err_status", st == 404, st)
check("err_content_type", hs.get("content-type", "").startswith("application/json"), hs.get("content-type"))
check("err_code", o["error"]["code"] == "resource_not_found")
check("err_message", o["error"]["message"] == "Order 123 not found")
check("err_trace", o["error"]["trace_id"] == "trace-abc")
check("err_details", o["error"]["details"] == {"field": "id"})

# offset pagination
st, hs, d = req("GET", "/items")
o = jbody(d)
check("items_status", st == 200, st)
check("items_len", len(o["items"]) == 2)
check("items_total", o["pagination"]["total"] == 57)
check("items_offset", o["pagination"]["offset"] == 20)
check("items_limit", o["pagination"]["limit"] == 5)

# limit > 100 -> 400 error JSON
st, hs, d = req("GET", "/items?limit=101")
o = jbody(d)
check("limit_over_status", st == 400, st)
check("limit_over_code", o["error"]["code"] == "invalid_pagination")
check("limit_over_message", "limit must be <= 100" in o["error"]["message"])

# cursor pagination
st, hs, d = req("GET", "/cursor")
o = jbody(d)
check("cursor_status", st == 200, st)
check("cursor_next", o["pagination"]["next_cursor"] == "cursor-2")
st, hs, d = req("GET", "/cursor?end=1")
o = jbody(d)
check("cursor_end_status", st == 200, st)
check("cursor_end_null", o["pagination"]["next_cursor"] is None)

# idempotency: reset, same key replays; different key creates
st, hs, d = req("POST", "/idem?reset=1", body="{}")
check("idem_reset_status", st == 200, st)
headers = {"Idempotency-Key": "k1", "Content-Type": "application/json"}
st1, hs1, d1 = req("POST", "/idem", body="{}", headers=headers)
st2, hs2, d2 = req("POST", "/idem", body="{}", headers=headers)
check("idem_first_status", st1 == 200, st1)
check("idem_second_status", st2 == 200, st2)
check("idem_body_equal", d1 == d2, (d1, d2))
check("idem_first_not_replay", hs1.get("x-idempotent-replay") == "false", hs1.get("x-idempotent-replay"))
check("idem_second_replay", hs2.get("x-idempotent-replay") == "true", hs2.get("x-idempotent-replay"))
o = jbody(d1)
check("idem_created", o.get("created") is True and o.get("key") == "k1")
st3, hs3, d3 = req("POST", "/idem", body="{}", headers={"Idempotency-Key": "k2"})
check("idem_diff_key", st3 == 200 and d3 != d1, (st3, d3))

# missing idempotency key -> 400 error JSON
st, hs, d = req("POST", "/idem", body="{}")
o = jbody(d)
check("idem_missing_status", st == 400, st)
check("idem_missing_code", o["error"]["code"] == "invalid_request")

# health / readiness
st, hs, d = req("GET", "/healthz")
o = jbody(d)
check("healthz_status", st == 200, st)
check("healthz_body", o["status"] == "ok")
st, hs, d = req("GET", "/readyz")
o = jbody(d)
check("readyz_status", st == 200, st)
check("readyz_body", o["status"] == "ready")
st, hs, d = req("GET", "/readyz?deps=0")
o = jbody(d)
check("readyz_fail_status", st == 503, st)
check("readyz_fail_body", o["status"] == "not_ready")

# CORS: allow wildcard without credentials; reject wildcard+credentials; preflight 204
st, hs, d = req("GET", "/cors", headers={"Origin": "https://example.com"})
check("cors_ok_status", st == 200, st)
check("cors_ok_origin", hs.get("access-control-allow-origin") == "*")
check("cors_ok_methods", hs.get("access-control-allow-methods") == "GET, POST")
st, hs, d = req("GET", "/cors?reject=1", headers={"Origin": "https://example.com"})
o = jbody(d)
check("cors_reject_status", st == 400, st)
check("cors_reject_code", o["error"]["code"] == "cors_credentials_wildcard")
st, hs, d = req("OPTIONS", "/cors-preflight", headers={"Origin": "https://example.com"})
check("preflight_status", st == 204, st)
check("preflight_origin", hs.get("access-control-allow-origin") == "*")
check("preflight_methods", hs.get("access-control-allow-methods") == "GET, POST")

print("http_ext_client_ok" if not fails else f"http_ext_client_fail={','.join(fails)}")
sys.exit(0 if not fails else 1)
