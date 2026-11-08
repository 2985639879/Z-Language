#!/usr/bin/env python3
"""Verify captured OTLP /v1/logs JSON bodies (M3-7 e2e)."""
import json
import sys

REQUIRED = [
    '"resourceLogs"',
    '"scopeLogs"',
    '"logRecords"',
    '"service.name"',
    '"stringValue":"svc-e2e"',
    '"body":{"stringValue":"otlp-e2e-body"}',
    '"severityText":"INFO"',
    '"timeUnixNano":"',
    '"z.std.log"',
]


def main():
    if len(sys.argv) != 2:
        print("usage: verify.py CAPTURE")
        return 2
    with open(sys.argv[1], "rb") as f:
        lines = [ln for ln in f.read().split(b"\n") if ln.strip()]
    if not lines:
        print("FAIL capture empty")
        return 1
    body = lines[0].decode("utf-8", "replace")
    try:
        obj = json.loads(body)
    except json.JSONDecodeError as e:
        print(f"FAIL json decode: {e}")
        return 1
    ok = True
    for needle in REQUIRED:
        if needle not in body:
            print(f"FAIL missing {needle}")
            ok = False
    # 结构化抽查
    recs = obj["resourceLogs"][0]["scopeLogs"][0]["logRecords"]
    if len(recs) != 2:
        print(f"FAIL expected 2 logRecords, got {len(recs)}")
        ok = False
    else:
        r0 = recs[0]
        if r0.get("severityText") != "INFO":
            print("FAIL record severityText")
            ok = False
        if r0.get("body", {}).get("stringValue") != "otlp-e2e-body":
            print("FAIL record body")
            ok = False
        if not str(r0.get("timeUnixNano", "")).isdigit():
            print("FAIL record timeUnixNano")
            ok = False
        svc = obj["resourceLogs"][0]["resource"]["attributes"][0]
        if svc.get("key") != "service.name" or svc.get("value", {}).get("stringValue") != "svc-e2e":
            print("FAIL service.name attribute")
            ok = False
    if ok:
        print("otlp_json_ok")
        return 0
    return 1


if __name__ == "__main__":
    sys.exit(main())
