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


def new_conn(port, settings=b""):
    s = socket.create_connection(("127.0.0.1", port), timeout=10)
    s.settimeout(10)
    s.sendall(b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n")
    s.sendall(hpack.frame(hpack.SETTINGS, 0, 0, settings))
    return s


def read_resp(s, sid, want_headers_first=False):
    """读取直到 sid 的 END_STREAM；返回 (status, body, headers_seen)。"""
    status = 0
    body = b""
    headers_seen = False
    while True:
        typ, flags, rsid, payload = hpack.read_frame(s)
        if typ == hpack.SETTINGS:
            if not (flags & hpack.ACK):
                s.sendall(hpack.frame(hpack.SETTINGS, hpack.ACK, 0, b""))
        elif typ == hpack.PING:
            if not (flags & hpack.ACK):
                s.sendall(hpack.frame(hpack.PING, hpack.ACK, 0, payload))
        elif typ == hpack.HEADERS and rsid == sid:
            headers = dict(hpack.decode(payload))
            status = int(headers.get(b":status", b"0"))
            headers_seen = True
            if want_headers_first and not (flags & hpack.END_STREAM):
                return status, body, headers_seen
            if flags & hpack.END_STREAM:
                return status, body, headers_seen
        elif typ == hpack.DATA and rsid == sid:
            body += payload
            if flags & hpack.END_STREAM:
                return status, body, headers_seen
        elif typ in (hpack.RST, hpack.GOAWAY):
            return status, body, headers_seen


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

        # ---- B. Huffman 头 + 动态表索引（同连接两请求） ----
        s = new_conn(port)
        block = hpack.enc_indexed(2) + hpack.enc_indexed(6)
        block += hpack.enc_literal_idx_name_huff(4, b"/hello")
        block += hpack.enc_literal_idx_name_huff(1, b"localhost")
        block += hpack.enc_literal_incremental(b"x-token", b"dyn-value")
        s.sendall(hpack.frame(hpack.HEADERS, hpack.END_HEADERS | hpack.END_STREAM, 1, block))
        st, body, _ = read_resp(s, 1)
        if st == 200 and body == b"hello http2":
            print("huffman_ok")
        else:
            print(f"FAIL huffman status={st} body={body!r}")
            ok = False
        block2 = hpack.enc_indexed(2) + hpack.enc_indexed(6)
        block2 += hpack.enc_literal_idx_name(4, b"/hello")
        block2 += hpack.enc_literal_idx_name(1, b"localhost")
        block2 += hpack.enc_indexed(62)  # 动态表索引（第一请求的 x-token 条目）
        s.sendall(hpack.frame(hpack.HEADERS, hpack.END_HEADERS | hpack.END_STREAM, 3, block2))
        st2, body2, _ = read_resp(s, 3)
        s.close()
        if st2 == 200 and body2 == b"hello http2":
            print("dynamic_table_ok")
        else:
            print(f"FAIL dynamic status={st2} body={body2!r}")
            ok = False

        # ---- C. CONTINUATION 分片 ----
        s = new_conn(port)
        blk = hpack.enc_indexed(2) + hpack.enc_indexed(6)
        blk += hpack.enc_literal_idx_name(4, b"/hello")
        blk += hpack.enc_literal_idx_name(1, b"localhost")
        cut = len(blk) // 2
        s.sendall(hpack.frame(hpack.HEADERS, hpack.END_STREAM, 1, blk[:cut]))
        s.sendall(hpack.frame(9, hpack.END_HEADERS, 1, blk[cut:]))  # CONTINUATION
        st, body, _ = read_resp(s, 1)
        s.close()
        if st == 200 and body == b"hello http2":
            print("continuation_ok")
        else:
            print(f"FAIL continuation status={st} body={body!r}")
            ok = False

        # ---- D. PADDED + PRIORITY ----
        s = new_conn(port)
        blk = hpack.enc_indexed(2) + hpack.enc_indexed(6)
        blk += hpack.enc_literal_idx_name(4, b"/hello")
        blk += hpack.enc_literal_idx_name(1, b"localhost")
        payload = b"\x02" + b"\x00\x00\x00\x00\x0f" + blk + b"XX"
        flags = hpack.END_HEADERS | hpack.END_STREAM | 0x8 | 0x20  # PADDED|PRIORITY
        s.sendall(hpack.frame(hpack.HEADERS, flags, 1, payload))
        st, body, _ = read_resp(s, 1)
        s.close()
        if st == 200 and body == b"hello http2":
            print("padded_priority_ok")
        else:
            print(f"FAIL padded status={st} body={body!r}")
            ok = False

        # ---- E. 流控：INITIAL_WINDOW_SIZE=0，等 WINDOW_UPDATE 后收 DATA ----
        settings = b"\x00\x04\x00\x00\x00\x00"  # id=4 INITIAL_WINDOW_SIZE=0
        s = new_conn(port, settings)
        s.sendall(enc_request(1, "GET", "/hello", b"", True))
        st, body, hseen = read_resp(s, 1, want_headers_first=True)
        if not hseen:
            print("FAIL flow control: no HEADERS")
            ok = False
        else:
            # 窗口为 0：HEADERS 后 DATA 应被阻塞（短超时内无帧）
            s.settimeout(0.3)
            blocked = True
            try:
                hpack.read_frame(s)
                blocked = False
            except socket.timeout:
                blocked = True
            except (EOFError, ConnectionError):
                blocked = False
            s.settimeout(10)
            wu = b"\x00\x00\x03\xe8"  # 1000
            s.sendall(hpack.frame(hpack.WINDOW_UPDATE, 0, 1, wu))
            s.sendall(hpack.frame(hpack.WINDOW_UPDATE, 0, 0, wu))
            st2, body2, _ = read_resp(s, 1)
            s.close()
            if st == 200 and blocked and body2 == b"hello http2":
                print("flow_control_ok")
            else:
                print(f"FAIL flow control status={st} blocked={blocked} body={body2!r}")
                ok = False

        if ok:
            print("h2_py_client_ok")
            return 0
        return 1
    finally:
        s.close()


if __name__ == "__main__":
    sys.exit(main())
