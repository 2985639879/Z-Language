#!/usr/bin/env python3
"""M3-29 h2c e2e：python raw h2c 服务端（供 Z h2c 客户端请求）。"""
import socket
import sys

import hpack


def handle(conn):
    try:
        preface = hpack.recv_exact(conn, 24)
        if preface != b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n":
            return
        conn.sendall(hpack.frame(hpack.SETTINGS, 0, 0, b""))
        responded = False
        while True:
            try:
                typ, flags, sid, payload = hpack.read_frame(conn)
            except EOFError:
                return
            if typ == hpack.SETTINGS:
                if not (flags & hpack.ACK):
                    conn.sendall(hpack.frame(hpack.SETTINGS, hpack.ACK, 0, b""))
            elif typ == hpack.PING:
                if not (flags & hpack.ACK):
                    conn.sendall(hpack.frame(hpack.PING, hpack.ACK, 0, payload))
            elif typ == hpack.HEADERS:
                hpack.decode(payload)  # 校验客户端 HPACK 子集可解
                if flags & hpack.END_STREAM:
                    responded = True
            elif typ == hpack.DATA:
                if flags & hpack.END_STREAM:
                    responded = True
            if responded:
                body = b"hello from py h2"
                hdrs = hpack.enc_literal_idx_name_huff(8, b"200")
                hdrs += hpack.enc_literal_idx_name_huff(31, b"text/plain")
                hdrs += hpack.enc_literal_idx_name(28, str(len(body)).encode())
                conn.sendall(hpack.frame(hpack.HEADERS, hpack.END_HEADERS, 1, hdrs))
                conn.sendall(hpack.frame(hpack.DATA, hpack.END_STREAM, 1, body))
                responded = False
            elif typ == hpack.GOAWAY:
                return
    except (EOFError, ConnectionError, OSError, ValueError):
        return
    finally:
        try:
            conn.close()
        except OSError:
            pass


def main():
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", 0))
    srv.listen(8)
    print(f"PORT={srv.getsockname()[1]}", flush=True)
    try:
        while True:
            conn, _ = srv.accept()
            handle(conn)
    except KeyboardInterrupt:
        pass
    finally:
        srv.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
