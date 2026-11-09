#!/usr/bin/env python3
"""M3-29 h2c e2e：python raw 客户端 → Z h2c 服务端（多流乱序 GET/POST/404）。"""
import socket
import sys

import hpack


def enc_request(sid, method, path, body, end_stream):
    block = b""
    block += hpack.enc_indexed(2 if method == "GET" else 3)
    block += hpack.enc_indexed(6)  # :scheme http
    block += hpack.enc_literal_idx_name(4, path.encode())      # :path
    block += hpack.enc_literal_idx_name(1, b"localhost")       # :authority
    if body:
        block += hpack.enc_literal_idx_name(28, str(len(body)).encode())
    flags = hpack.END_HEADERS | (hpack.END_STREAM if end_stream else 0)
    return hpack.frame(hpack.HEADERS, flags, sid, block)


def main():
    if len(sys.argv) != 2:
        print("usage: client.py PORT")
        return 2
    port = int(sys.argv[1])
    s = socket.create_connection(("127.0.0.1", port), timeout=10)
    s.settimeout(10)
    ok = True
    try:
        s.sendall(b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n")
        hpack.send_settings(s)
        # 交错 3 流：1 GET /hello、3 POST /echo、5 GET /missing(END_STREAM 在 HEADERS)
        # 完成顺序设计为 5 → 3 → 1（响应应乱序）。
        s.sendall(enc_request(1, "GET", "/hello", b"", False))
        s.sendall(enc_request(3, "POST", "/echo", b"hi", False))
        s.sendall(hpack.frame(hpack.DATA, 0, 3, b"hi"))
        s.sendall(enc_request(5, "GET", "/missing", b"", True))
        s.sendall(hpack.frame(hpack.DATA, hpack.END_STREAM, 3, b""))
        s.sendall(hpack.frame(hpack.DATA, hpack.END_STREAM, 1, b""))

        bodies = {}
        status = {}
        order = []
        done = set()
        while len(done) < 3:
            typ, flags, sid, payload = hpack.read_frame(s)
            if typ == hpack.SETTINGS:
                if not (flags & hpack.ACK):
                    s.sendall(hpack.frame(hpack.SETTINGS, hpack.ACK, 0, b""))
            elif typ == hpack.PING:
                if not (flags & hpack.ACK):
                    s.sendall(hpack.frame(hpack.PING, hpack.ACK, 0, payload))
            elif typ == hpack.HEADERS:
                headers = dict(hpack.decode(payload))
                status[sid] = int(headers.get(b":status", b"0"))
                if flags & hpack.END_STREAM:
                    done.add(sid)
                    order.append(sid)
            elif typ == hpack.DATA:
                bodies[sid] = bodies.get(sid, b"") + payload
                if flags & hpack.END_STREAM:
                    done.add(sid)
                    order.append(sid)
            elif typ in (hpack.RST, hpack.GOAWAY):
                print(f"FAIL terminated type={typ}")
                ok = False
                break
        if status.get(1) == 200 and bodies.get(1, b"") == b"hello http2":
            print("stream1_get_ok")
        else:
            print(f"FAIL stream1 status={status.get(1)} body={bodies.get(1)!r}")
            ok = False
        if status.get(3) == 200 and bodies.get(3, b"") == b"hi":
            print("stream3_post_echo_ok")
        else:
            print(f"FAIL stream3 status={status.get(3)} body={bodies.get(3)!r}")
            ok = False
        if status.get(5) == 404 and b"not found" in bodies.get(5, b""):
            print("stream5_404_ok")
        else:
            print(f"FAIL stream5 status={status.get(5)} body={bodies.get(5)!r}")
            ok = False
        if order == [5, 3, 1]:
            print("out_of_order_ok")
        else:
            print(f"FAIL order={order}")
            ok = False
        if ok:
            print("h2_py_client_ok")
            return 0
        return 1
    finally:
        s.close()


if __name__ == "__main__":
    sys.exit(main())
