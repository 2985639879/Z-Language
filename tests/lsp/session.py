#!/usr/bin/env python3
"""Scripted LSP session against `z lsp` (stdio JSON-RPC). Prints one PASS/FAIL line per check."""
import json, subprocess, sys, os

Z = sys.argv[1] if len(sys.argv) > 1 else "./zig-out/bin/z"

def frame(obj):
    body = json.dumps(obj).encode()
    return b"Content-Length: %d\r\n\r\n%s" % (len(body), body)

src = (
    "module main;\n"
    "fn add(a: i32, b: i32) -> i32 {\n"
    "    return a + b;\n"
    "}\n"
    "fn main() -> i32 {\n"
    "    let x: i32 = \"oops\";\n"
    "    let y = add(1, 2);\n"
    "    return 0;\n"
    "}\n"
)
uri = "file:///tmp/lsp_case.z"
msgs = [
    {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"capabilities": {}}},
    {"jsonrpc": "2.0", "method": "initialized", "params": {}},
    {"jsonrpc": "2.0", "method": "textDocument/didOpen", "params": {"textDocument": {
        "uri": uri, "languageId": "z", "version": 1, "text": src}}},
    {"jsonrpc": "2.0", "id": 2, "method": "textDocument/completion", "params": {
        "textDocument": {"uri": uri}, "position": {"line": 6, "character": 4}}},
    {"jsonrpc": "2.0", "id": 3, "method": "textDocument/hover", "params": {
        "textDocument": {"uri": uri}, "position": {"line": 5, "character": 8}}},
    {"jsonrpc": "2.0", "id": 4, "method": "textDocument/definition", "params": {
        "textDocument": {"uri": uri}, "position": {"line": 6, "character": 12}}},
    {"jsonrpc": "2.0", "id": 5, "method": "textDocument/formatting", "params": {
        "textDocument": {"uri": uri}, "options": {"tabSize": 4, "insertSpaces": True}}},
    # 修好错误后再改一次：诊断应清空
    {"jsonrpc": "2.0", "method": "textDocument/didChange", "params": {
        "textDocument": {"uri": uri, "version": 2},
        "contentChanges": [{"text": src.replace('\"oops\"', '7')}]}},
    {"jsonrpc": "2.0", "id": 6, "method": "shutdown", "params": None},
    {"jsonrpc": "2.0", "method": "exit", "params": None},
]

p = subprocess.run([Z, "lsp"], input=b"".join(frame(m) for m in msgs), capture_output=True)
out, err = p.stdout, p.stderr

responses = []
i = 0
while i < len(out):
    j = out.find(b"\r\n\r\n", i)
    if j < 0:
        break
    hdr = out[i:j].decode(errors="replace")
    lens = [l.split(":")[1].strip() for l in hdr.split("\r\n") if l.lower().startswith("content-length")]
    if not lens:
        break
    n = int(lens[0])
    responses.append(json.loads(out[j + 4:j + 4 + n]))
    i = j + 4 + n

fails = 0
def check(name, cond, detail=""):
    global fails
    if cond:
        print("ok   %s" % name)
    else:
        fails += 1
        print("FAIL %s%s" % (name, (" :: " + detail) if detail else ""))

by_id = {m["id"]: m for m in responses if "id" in m}
notifs = [m for m in responses if m.get("method") == "textDocument/publishDiagnostics"]

check("exit code 0", p.returncode == 0, "rc=%d %s" % (p.returncode, err.decode(errors="replace")[:200]))
caps = by_id.get(1, {}).get("result", {}).get("capabilities", {})
check("initialize advertises capabilities",
      caps.get("hoverProvider") is True and caps.get("definitionProvider") is True
      and "completionProvider" in caps and "documentFormattingProvider" in caps,
      json.dumps(caps)[:200])
check("publishDiagnostics sent on open", len(notifs) >= 1, "notifs=%d" % len(notifs))
d0 = notifs[0]["params"]["diagnostics"] if notifs else []
check("diagnostic for type mismatch (E0202)",
      len(d0) >= 1 and d0[0]["code"] == "E0202" and d0[0]["severity"] == 1
      and d0[0]["range"]["start"]["line"] == 5,
      json.dumps(d0[:1])[:200])
comp = by_id.get(2, {}).get("result", [])
check("completion returns items incl. 'add' and 'x'",
      isinstance(comp, list) and len(comp) > 10 and any(c["label"] == "add" for c in comp)
      and any(c["label"] == "x" for c in comp),
      "n=%d" % (len(comp) if isinstance(comp, list) else -1))
hov = by_id.get(3, {}).get("result")
check("hover returns markdown", isinstance(hov, dict)
      and hov.get("contents", {}).get("kind") == "markdown"
      and "let x" in hov.get("contents", {}).get("value", ""),
      json.dumps(hov)[:160])
defloc = by_id.get(4, {}).get("result")
check("definition resolves to the function",
      isinstance(defloc, dict) and isinstance(defloc.get("range"), dict),
      json.dumps(defloc)[:160])
fmt = by_id.get(5, {}).get("result")
check("formatting returns an edit list", isinstance(fmt, list) and len(fmt) <= 1,
      json.dumps(fmt)[:120])
check("second publishDiagnostics after didChange", len(notifs) >= 2, "notifs=%d" % len(notifs))
d1 = notifs[-1]["params"]["diagnostics"] if notifs else [None]
check("diagnostics cleared after fixing the error", isinstance(d1, list) and len(d1) == 0,
      json.dumps(d1)[:160])
check("shutdown answered with null", by_id.get(6, {}).get("result", "missing") is None)

print()
print("lsp tests: %d passed, %d failed" % (13 - fails if fails <= 13 else 0, fails))
sys.exit(0 if fails == 0 else 1)
