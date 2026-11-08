#!/usr/bin/env python3
"""M3-16 minimal WebSocket echo server (python stdlib only).

Completes RFC6455 handshake, decodes client masked frames, echoes text/binary,
answers ping with pong, echoes close then closes. Serves until SIGTERM.
Prints "PORT=<n>" on stdout first.
"""

import base64
import hashlib
import socket
import sys
import threading

GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"


def recv_exact(conn, n):
    buf = b""
    while len(buf) < n:
        chunk = conn.recv(n - len(buf))
        if not chunk:
            raise EOFError
        buf += chunk
    return buf


def accept_key(key):
    return base64.b64encode(hashlib.sha1((key + GUID).encode()).digest()).decode()


def send_frame(conn, opcode, payload):
    h = bytes([0x80 | opcode])
    n = len(payload)
    if n < 126:
        h += bytes([n])
    elif n <= 65535:
        h += bytes([126]) + n.to_bytes(2, "big")
    else:
        h += bytes([127]) + n.to_bytes(8, "big")
    conn.sendall(h + payload)


def read_frame(conn):
    b0, b1 = recv_exact(conn, 2)
    fin = b0 & 0x80
    opcode = b0 & 0x0F
    masked = b1 & 0x80
    ln = b1 & 0x7F
    if ln == 126:
        ln = int.from_bytes(recv_exact(conn, 2), "big")
    elif ln == 127:
        ln = int.from_bytes(recv_exact(conn, 8), "big")
    mask = recv_exact(conn, 4) if masked else b""
    data = recv_exact(conn, ln) if ln else b""
    if masked:
        data = bytes(c ^ mask[i % 4] for i, c in enumerate(data))
    return fin, opcode, masked, data


def handle(conn):
    try:
        req = b""
        while b"\r\n\r\n" not in req:
            chunk = conn.recv(4096)
            if not chunk:
                return
            req += chunk
        key = None
        for line in req.split(b"\r\n"):
            if line.lower().startswith(b"sec-websocket-key:"):
                key = line.split(b":", 1)[1].strip().decode()
                break
        if key is None:
            conn.close()
            return
        resp = (
            "HTTP/1.1 101 Switching Protocols\r\n"
            "Upgrade: websocket\r\n"
            "Connection: Upgrade\r\n"
            f"Sec-WebSocket-Accept: {accept_key(key)}\r\n\r\n"
        )
        conn.sendall(resp.encode())
        while True:
            fin, opcode, masked, data = read_frame(conn)
            if opcode == 1 or opcode == 2:
                send_frame(conn, opcode, data)
            elif opcode == 9:
                send_frame(conn, 10, data)
            elif opcode == 8:
                send_frame(conn, 8, data)
                break
            elif opcode == 10:
                continue
    except (EOFError, ConnectionError, OSError):
        pass
    finally:
        try:
            conn.close()
        except OSError:
            pass


def main():
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", 0))
    srv.listen(16)
    print(f"PORT={srv.getsockname()[1]}", flush=True)
    try:
        while True:
            conn, _ = srv.accept()
            threading.Thread(target=handle, args=(conn,), daemon=True).start()
    except KeyboardInterrupt:
        pass
    finally:
        srv.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
