"""Minimal HPACK subset shared by tests/http2 python client/server.

Only static-table indexes + literal without indexing (no Huffman/dynamic table),
mirroring std/http2.z subset.
"""

STATIC = [
    (b":authority", b""), (b":method", b"GET"), (b":method", b"POST"), (b":path", b"/"),
    (b":path", b"/index.html"), (b":scheme", b"http"), (b":scheme", b"https"),
    (b":status", b"200"), (b":status", b"204"), (b":status", b"206"), (b":status", b"304"),
    (b":status", b"400"), (b":status", b"404"), (b":status", b"500"),
    (b"accept-charset", b""), (b"accept-encoding", b"gzip, deflate"), (b"accept-language", b""),
    (b"accept-ranges", b""), (b"accept", b""), (b"access-control-allow-origin", b""),
    (b"age", b""), (b"allow", b""), (b"authorization", b""), (b"cache-control", b""),
    (b"content-disposition", b""), (b"content-encoding", b""), (b"content-language", b""),
    (b"content-length", b""), (b"content-location", b""), (b"content-range", b""),
    (b"content-type", b""), (b"cookie", b""), (b"date", b""), (b"etag", b""),
    (b"expect", b""), (b"expires", b""), (b"from", b""), (b"host", b""), (b"if-match", b""),
    (b"if-modified-since", b""), (b"if-none-match", b""), (b"if-range", b""),
    (b"if-unmodified-since", b""), (b"last-modified", b""), (b"link", b""),
    (b"location", b""), (b"max-forwards", b""), (b"proxy-authenticate", b""),
    (b"proxy-authorization", b""), (b"range", b""), (b"referer", b""), (b"refresh", b""),
    (b"retry-after", b""), (b"server", b""), (b"set-cookie", b""),
    (b"strict-transport-security", b""), (b"transfer-encoding", b""),
    (b"user-agent", b""), (b"vary", b""), (b"via", b""), (b"www-authenticate", b""),
]


def enc_int(value, prefix_bits, first_bits=0):
    maxv = (1 << prefix_bits) - 1
    if value < maxv:
        return bytes([first_bits | value])
    out = bytearray([first_bits | maxv])
    value -= maxv
    while value >= 128:
        out.append((value % 128) | 0x80)
        value //= 128
    out.append(value)
    return bytes(out)


def dec_int(buf, pos, prefix_bits):
    maxv = (1 << prefix_bits) - 1
    value = buf[pos] & maxv
    pos += 1
    if value < maxv:
        return value, pos
    shift = 0
    while pos < len(buf):
        b = buf[pos]
        pos += 1
        value += (b & 0x7F) << shift
        if not (b & 0x80):
            break
        shift += 7
    return value, pos


def enc_str(s):
    b = s if isinstance(s, bytes) else s.encode()
    return enc_int(len(b), 7) + b


def enc_indexed(idx):
    return enc_int(idx, 7, 0x80)


def enc_literal_idx_name(idx, value):
    return enc_int(idx, 4, 0x00) + enc_str(value)


def enc_literal(name, value):
    return enc_int(0, 4, 0x00) + enc_str(name) + enc_str(value)


def dec_str(buf, pos):
    if buf[pos] & 0x80:
        raise ValueError("huffman")
    n, pos = dec_int(buf, pos, 7)
    return bytes(buf[pos:pos + n]), pos + n


def decode(block):
    headers = []
    pos = 0
    while pos < len(block):
        b = block[pos]
        if b & 0x80:
            idx, pos = dec_int(block, pos, 7)
            if idx == 0 or idx > len(STATIC):
                raise ValueError(f"bad index {idx}")
            headers.append(STATIC[idx - 1])
        elif b & 0x40 or b & 0x20:
            raise ValueError("dynamic table unsupported")
        else:
            idx, pos = dec_int(block, pos, 4)
            if idx == 0:
                name, pos = dec_str(block, pos)
            else:
                name = STATIC[idx - 1][0]
            value, pos = dec_str(block, pos)
            headers.append((name, value))
    return headers


# frame helpers
DATA, HEADERS, SETTINGS, PING, GOAWAY, WINDOW_UPDATE, RST = 0, 1, 4, 6, 7, 8, 3
END_STREAM, ACK, END_HEADERS = 0x1, 0x1, 0x4


def frame(typ, flags, sid, payload=b""):
    n = len(payload)
    return bytes([(n >> 16) & 0xFF, (n >> 8) & 0xFF, n & 0xFF, typ, flags,
                  (sid >> 24) & 0x7F, (sid >> 16) & 0xFF, (sid >> 8) & 0xFF, sid & 0xFF]) + payload


def send_settings(sock):
    sock.sendall(frame(SETTINGS, 0, 0, b""))


def recv_exact(sock, n):
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise EOFError
        buf += chunk
    return buf


def read_frame(sock):
    hdr = recv_exact(sock, 9)
    ln = (hdr[0] << 16) | (hdr[1] << 8) | hdr[2]
    typ = hdr[3]
    flags = hdr[4]
    sid = ((hdr[5] & 0x7F) << 24) | (hdr[6] << 16) | (hdr[7] << 8) | hdr[8]
    payload = recv_exact(sock, ln) if ln else b""
    return typ, flags, sid, payload
