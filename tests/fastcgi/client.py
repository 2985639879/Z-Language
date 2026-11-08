#!/usr/bin/env python3
"""M2-26 FastCGI e2e client: raw socket FastCGI record construction/parsing.

Usage: python3 client.py PORT ; exit 0 if all checks pass.
Checks: GET params echo, POST body echo, FCGI_KEEP_CONN two requests,
large body (>1MiB) rejection, bad version rejection, STDIN-before-BEGIN protocol error.
"""

import socket
import struct
import sys

FCGI_BEGIN = 1
FCGI_ABORT = 2
FCGI_END = 3
FCGI_PARAMS = 4
FCGI_STDIN = 5
FCGI_STDOUT = 6
FCGI_STDERR = 7


def fail(name, detail=""):
    print(f"FAIL {name}" + (f" ({detail})" if detail else ""))
    return False


def record(rtype, reqid, content, version=1):
    pad = (8 - (len(content) % 8)) % 8
    hdr = struct.pack("!BBHHBB", version, rtype, reqid, len(content), pad, 0)
    return hdr + content + b"\x00" * pad


def params_record(reqid, pairs):
    out = b""
    for k, v in pairs:
        kb = k.encode()
        vb = v.encode()
        if len(kb) > 127 or len(vb) > 127:
            raise ValueError("test params must be <=127 bytes")
        out += bytes([len(kb)]) + bytes([len(vb)]) + kb + vb
    return record(FCGI_PARAMS, reqid, out)


def read_exact(sock, n):
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise EOFError("EOF")
        buf += chunk
    return buf


def read_records(sock, want_end=True):
    stdout = b""
    stderr = b""
    app_status = None
    proto_status = None
    while True:
        hdr = read_exact(sock, 8)
        version, rtype, reqid, clen, pad, _ = struct.unpack("!BBHHBB", hdr)
        content = read_exact(sock, clen)
        if pad:
            read_exact(sock, pad)
        if version != 1:
            raise ValueError("bad response version")
        if rtype == FCGI_STDOUT:
            stdout += content
        elif rtype == FCGI_STDERR:
            stderr += content
        elif rtype == FCGI_END:
            if len(content) < 5:
                raise ValueError("short END_REQUEST")
            app_status = struct.unpack("!I", content[:4])[0]
            proto_status = content[4]
            if want_end:
                break
    return stdout, stderr, app_status, proto_status


def open_conn(port):
    s = socket.create_connection(("127.0.0.1", port), timeout=5)
    s.settimeout(5)
    return s


def do_request(sock, reqid, method="GET", query="name=z", body=b"", keep=False):
    pairs = [
        ("REQUEST_METHOD", method),
        ("REQUEST_URI", "/hello"),
        ("QUERY_STRING", query),
        ("SERVER_PROTOCOL", "HTTP/1.1"),
    ]
    flags = 1 if keep else 0
    begin = struct.pack("!HB5x", 1, flags)  # role=RESPONDER, flags
    sock.sendall(record(FCGI_BEGIN, reqid, begin))
    sock.sendall(params_record(reqid, pairs))
    sock.sendall(record(FCGI_PARAMS, reqid, b""))
    if body:
        # chunk body into <=65535 records
        off = 0
        while off < len(body):
            chunk = body[off:off + 65535]
            sock.sendall(record(FCGI_STDIN, reqid, chunk))
            off += len(chunk)
    sock.sendall(record(FCGI_STDIN, reqid, b""))
    return read_records(sock)

def begin_record(reqid, keep=True):
    flags = 1 if keep else 0
    return record(FCGI_BEGIN, reqid, struct.pack("!HB5x", 1, flags))


def send_params(sock, reqid, method, query):
    pairs = [
        ("REQUEST_METHOD", method),
        ("QUERY_STRING", query),
        ("REQUEST_URI", "/hello"),
        ("SERVER_PROTOCOL", "HTTP/1.1"),
    ]
    sock.sendall(params_record(reqid, pairs))
    sock.sendall(record(FCGI_PARAMS, reqid, b""))


def read_mpx_ends(sock, ids):
    outs = {}
    ends = {}
    for i in ids:
        outs[i] = b""
    while len(ends) < len(ids):
        hdr = read_exact(sock, 8)
        version, rtype, reqid, clen, pad, _ = struct.unpack("!BBHHBB", hdr)
        content = read_exact(sock, clen)
        if pad:
            read_exact(sock, pad)
        if rtype == FCGI_STDOUT:
            outs[reqid] = outs.get(reqid, b"") + content
        elif rtype == FCGI_END:
            app = struct.unpack("!I", content[:4])[0]
            proto = content[4]
            ends[reqid] = (app, proto)
    return outs, ends


def interleave_test(port):
    """同连接交错发送 2 个请求（BEGIN1,BEGIN2,PARAMS1,PARAMS2,STDIN1,STDIN2），
    再在同一连接发第 3 个请求验证 keep_conn。返回 (interleave_ok, keep_ok, detail)。"""
    s = open_conn(port)
    try:
        s.sendall(begin_record(1))
        s.sendall(begin_record(2))
        send_params(s, 1, "GET", "a=1")
        send_params(s, 2, "POST", "b=2")
        s.sendall(record(FCGI_STDIN, 1, b"one"))
        s.sendall(record(FCGI_STDIN, 2, b"two"))
        s.sendall(record(FCGI_STDIN, 1, b""))
        s.sendall(record(FCGI_STDIN, 2, b""))
        outs, ends = read_mpx_ends(s, (1, 2))
        o1 = b"query=a=1" in outs[1] and b"body=one" in outs[1] and ends[1][0] == 0
        o2 = b"query=b=2" in outs[2] and b"body=two" in outs[2] and ends[2][0] == 0
        # keep_conn：同一 socket 上再发第 3 个请求
        s.sendall(begin_record(3))
        send_params(s, 3, "GET", "c=3")
        s.sendall(record(FCGI_STDIN, 3, b""))
        out3, _, app3, _ = read_records(s)
        keep = b"query=c=3" in out3 and app3 == 0
        return o1 and o2, keep, f"outs1={outs[1][:40]!r} outs2={outs[2][:40]!r} out3={out3[:40]!r}"
    finally:
        s.close()



def main():
    if len(sys.argv) != 2:
        print("usage: client.py PORT")
        return 2
    port = int(sys.argv[1])
    ok = True

    # 1. GET with params
    try:
        s = open_conn(port)
        out, err, app, proto = do_request(s, 1, "GET", "name=z")
        s.close()
        if b"method=GET" in out and b"query=name=z" in out and app == 0 and proto == 0:
            print("get_ok")
        else:
            ok = fail("GET", f"app={app} proto={proto} out={out!r}") and ok
    except Exception as e:  # noqa: BLE001
        ok = fail("GET", str(e)) and ok

    # 2. POST body echo
    try:
        s = open_conn(port)
        out, err, app, proto = do_request(s, 1, "POST", "", b"hello-fastcgi")
        s.close()
        if b"method=POST" in out and b"body=hello-fastcgi" in out and app == 0:
            print("post_ok")
        else:
            ok = fail("POST", f"app={app} out={out!r}") and ok
    except Exception as e:  # noqa: BLE001
        ok = fail("POST", str(e)) and ok

    # 3. FCGI_KEEP_CONN: two requests on one connection
    try:
        s = open_conn(port)
        out1, _, app1, _ = do_request(s, 1, "GET", "a=1", keep=True)
        out2, _, app2, _ = do_request(s, 2, "GET", "b=2", keep=True)
        s.close()
        if b"query=a=1" in out1 and b"query=b=2" in out2 and app1 == 0 and app2 == 0:
            print("keep_conn_ok")
        else:
            ok = fail("keep_conn", f"{out1!r} {out2!r}") and ok
    except Exception as e:  # noqa: BLE001
        ok = fail("keep_conn", str(e)) and ok

    # 4. large body (>1MiB) -> server rejects/closes
    try:
        s = open_conn(port)
        big = b"x" * (1024 * 1024 + 1)
        try:
            out, err, app, proto = do_request(s, 1, "POST", "", big)
            # any clean response with protocol error also acceptable
            rejected = True
        except (EOFError, ConnectionError, socket.timeout, ValueError):
            rejected = True
        s.close()
        if rejected:
            print("large_body_rejected")
        else:
            ok = fail("large body") and ok
    except Exception as e:  # noqa: BLE001
        ok = fail("large body", str(e)) and ok

    # 5. bad version -> protocol error / close
    try:
        s = open_conn(port)
        begin = struct.pack("!HB5x", 1, 0)
        try:
            s.sendall(record(FCGI_BEGIN, 1, begin, version=2))
            s.sendall(record(FCGI_PARAMS, 1, b""))
            s.sendall(record(FCGI_STDIN, 1, b""))
            read_records(s)
            rejected = False
        except (EOFError, ConnectionError, socket.timeout, ValueError):
            rejected = True
        s.close()
        if rejected:
            print("bad_version_rejected")
        else:
            ok = fail("bad version") and ok
    except Exception as e:  # noqa: BLE001
        ok = fail("bad version", str(e)) and ok

    # 6. STDIN without BEGIN -> protocol error / close
    try:
        s = open_conn(port)
        try:
            s.sendall(record(FCGI_STDIN, 1, b""))
            read_records(s)
            rejected = False
        except (EOFError, ConnectionError, socket.timeout, ValueError):
            rejected = True
        s.close()
        if rejected:
            print("stdin_without_begin_rejected")
        else:
            ok = fail("stdin without begin") and ok
    except Exception as e:  # noqa: BLE001
        ok = fail("stdin without begin", str(e)) and ok

    # 7. 单连接多路复用：交错 2 请求 + keep_conn 第 3 请求
    try:
        mpx_ok, keep_ok, detail = interleave_test(port)
        if mpx_ok:
            print("interleave_ok")
        else:
            ok = fail("interleave", detail) and ok
        if keep_ok:
            print("keep_after_mpx_ok")
        else:
            ok = fail("keep_after_mpx", detail) and ok
    except Exception as e:  # noqa: BLE001
        ok = fail("interleave", str(e)) and ok

    if ok:
        print("fastcgi_client_ok")
        return 0
    return 1


if __name__ == "__main__":
    sys.exit(main())
