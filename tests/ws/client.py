#!/usr/bin/env python3
"""M2-24 WebSocket e2e client (python stdlib raw sockets).

Checks against tests/ws/server_main.z (`GET /ws`):
  1. handshake: 101 + correct Sec-WebSocket-Accept (SHA1/RFC6455 GUID)
  2. masked text frame echo
  3. masked binary frame echo
  4. ping -> pong (same payload)
  5. close 1000 handshake
  6. oversized (>1MiB) frame declaration -> server closes/rejects

Usage: python3 client.py PORT ; exits 0 on all-pass, 1 on failure.
"""

import base64
import hashlib
import os
import socket
import struct
import sys
import time

GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
MAX_FRAME = 1 << 20


def fail(name, detail=""):
    print(f"FAIL {name}" + (f" ({detail})" if detail else ""))
    return False


def accept_key(key):
    return base64.b64encode(hashlib.sha1((key + GUID).encode()).digest()).decode()


def handshake(host, port, path="/ws"):
    s = socket.create_connection((host, port), timeout=5)
    s.settimeout(5)
    key = base64.b64encode(os.urandom(16)).decode()
    req = (
        f"GET {path} HTTP/1.1\r\nHost: {host}:{port}\r\n"
        f"Upgrade: websocket\r\nConnection: Upgrade\r\n"
        f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n"
    )
    s.sendall(req.encode())
    expected_accept = accept_key(key)
    buf = b""
    while b"\r\n\r\n" not in buf:
        chunk = s.recv(4096)
        if not chunk:
            raise RuntimeError("EOF during handshake")
        buf += chunk
    head, rest = buf.split(b"\r\n\r\n", 1)
    lines = head.decode("latin1").split("\r\n")
    status = lines[0]
    hdrs = {}
    for line in lines[1:]:
        if ":" in line:
            k, v = line.split(":", 1)
            hdrs[k.strip().lower()] = v.strip()
    return s, status, hdrs, rest, expected_accept, lines


def send_frame(sock, opcode, payload):
    if isinstance(payload, str):
        payload = payload.encode()
    mask = os.urandom(4)
    n = len(payload)
    hdr = bytes([0x80 | opcode])
    if n < 126:
        hdr += bytes([0x80 | n])
    elif n < 65536:
        hdr += bytes([0x80 | 126]) + struct.pack("!H", n)
    else:
        hdr += bytes([0x80 | 127]) + struct.pack("!Q", n)
    masked = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
    sock.sendall(hdr + mask + masked)


def recv_exact(sock, n):
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise RuntimeError("EOF")
        buf += chunk
    return buf


def recv_frame(sock, buf=b""):
    # buf: already-buffered bytes from handshake read
    data = buf
    while len(data) < 2:
        data += recv_exact(sock, 2 - len(data))
    b0, b1 = data[0], data[1]
    opcode = b0 & 0x0F
    fin = b0 & 0x80
    n = b1 & 0x7F
    off = 2
    if n == 126:
        while len(data) < off + 2:
            data += recv_exact(sock, off + 2 - len(data))
        n = struct.unpack("!H", data[off:off + 2])[0]
        off += 2
    elif n == 127:
        while len(data) < off + 8:
            data += recv_exact(sock, off + 8 - len(data))
        n = struct.unpack("!Q", data[off:off + 8])[0]
        off += 8
    while len(data) < off + n:
        data += recv_exact(sock, off + n - len(data))
    payload = data[off:off + n]
    return fin, opcode, payload, data[off + n:]


def main():
    if len(sys.argv) != 2:
        print("usage: client.py PORT")
        return 2
    port = int(sys.argv[1])
    ok = True

    # 1. handshake
    try:
        s, status, hdrs, rest, expected_accept, lines = handshake("127.0.0.1", port)
    except Exception as e:  # noqa: BLE001
        print(f"FAIL handshake ({e})")
        return 1
    if "101" not in status:
        ok = fail("handshake status", status) and ok
    else:
        print("handshake=101")
    key_hdr = hdrs.get("sec-websocket-accept", "")
    up = hdrs.get("upgrade", "").lower()
    conn_hdr = hdrs.get("connection", "").lower()
    if up == "websocket" and conn_hdr == "upgrade":
        print("upgrade_header=websocket")
    else:
        ok = fail("upgrade/connection header", f"{up}/{conn_hdr}") and ok
    if key_hdr == expected_accept:
        print("accept_header=ok")
    else:
        ok = fail("Sec-WebSocket-Accept", f"got={key_hdr!r} want={expected_accept!r}") and ok

    # 2. text echo
    try:
        send_frame(s, 1, "hello-ws")
        fin, op, payload, rest = recv_frame(s, rest)
        if op == 1 and payload == b"hello-ws":
            print("text_echo=ok")
        else:
            ok = fail("text echo", f"op={op} payload={payload!r}") and ok
    except Exception as e:  # noqa: BLE001
        ok = fail("text echo", str(e)) and ok

    # 3. binary echo
    try:
        binmsg = bytes([0, 1, 2, 255, 254, 7])
        send_frame(s, 2, binmsg)
        fin, op, payload, rest = recv_frame(s, rest)
        if op == 2 and payload == binmsg:
            print("binary_echo=ok")
        else:
            ok = fail("binary echo", f"op={op} payload={payload!r}") and ok
    except Exception as e:  # noqa: BLE001
        ok = fail("binary echo", str(e)) and ok

    # 4. ping -> pong
    try:
        send_frame(s, 9, "pp")
        fin, op, payload, rest = recv_frame(s, rest)
        if op == 10 and payload == b"pp":
            print("ping_pong=ok")
        else:
            ok = fail("ping/pong", f"op={op} payload={payload!r}") and ok
    except Exception as e:  # noqa: BLE001
        ok = fail("ping/pong", str(e)) and ok

    # 5. close 1000
    try:
        send_frame(s, 8, struct.pack("!H", 1000))
        fin, op, payload, rest = recv_frame(s, rest)
        if op == 8:
            code = struct.unpack("!H", payload[:2])[0] if len(payload) >= 2 else None
            if code in (1000, None):
                print("close_1000=ok")
            else:
                ok = fail("close code", str(code)) and ok
        else:
            ok = fail("close handshake", f"op={op}") and ok
    except Exception as e:  # noqa: BLE001
        ok = fail("close handshake", str(e)) and ok
    try:
        s.close()
    except Exception:  # noqa: BLE001
        pass

    # 6. oversized frame -> reject/close
    try:
        s2, status2, hdrs2, rest2, ea2, lines2 = handshake("127.0.0.1", port)
        # declare a >1MiB payload but send only the header + a little, then expect close.
        n = MAX_FRAME + 1024
        mask = os.urandom(4)
        hdr = bytes([0x82, 0x80 | 127]) + struct.pack("!Q", n) + mask
        s2.sendall(hdr + b"x" * 16)
        s2.settimeout(5)
        rejected = False
        try:
            while True:
                fin, op, payload, rest2 = recv_frame(s2, rest2)
                if op == 8:
                    rejected = True
                    break
        except (socket.timeout, ConnectionError, RuntimeError, ValueError):
            rejected = True
        s2.close()
        if rejected:
            print("oversized_rejected=ok")
        else:
            ok = fail("oversized frame") and ok
    except Exception as e:  # noqa: BLE001
        ok = fail("oversized frame", str(e)) and ok

    # 7. explicit handler-set upgrade headers (/ws-explicit): exactly one each, echo works.
    try:
        s3, status3, hdrs3, rest3, ea3, lines3 = handshake("127.0.0.1", port, "/ws-explicit")
        def count_header(lines, name):
            return sum(1 for ln in lines[1:] if ln.lower().startswith(name.lower() + ":"))
        if (
            "101" in status3
            and hdrs3.get("upgrade", "").lower() == "websocket"
            and hdrs3.get("connection", "").lower() == "upgrade"
            and hdrs3.get("sec-websocket-accept", "") == ea3
            and count_header(lines3, "upgrade") == 1
            and count_header(lines3, "connection") == 1
            and count_header(lines3, "sec-websocket-accept") == 1
        ):
            print("explicit_headers=ok")
        else:
            ok = fail("explicit headers", f"{status3} {hdrs3}") and ok
        send_frame(s3, 1, "explicit-path")
        fin, op, payload, rest3 = recv_frame(s3, rest3)
        if op == 1 and payload == b"explicit-path":
            print("explicit_echo=ok")
        else:
            ok = fail("explicit echo", f"op={op} payload={payload!r}") and ok
        send_frame(s3, 8, struct.pack("!H", 1000))
        recv_frame(s3, rest3)
        s3.close()
    except Exception as e:  # noqa: BLE001
        ok = fail("explicit headers path", str(e)) and ok

    if ok:
        print("ws_client_ok")
        return 0
    return 1


if __name__ == "__main__":
    sys.exit(main())
