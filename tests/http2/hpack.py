"""Minimal HPACK subset shared by tests/http2 python client/server.

Static-table indexes + literals + Huffman strings + dynamic-table encoder
(decode via dynamic indices is Z-server side).
"""
from huffman_table import CODES, LENS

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
    huff = bool(buf[pos] & 0x80)
    n, pos = dec_int(buf, pos, 7)
    raw = bytes(buf[pos:pos + n])
    return (huff_decode(raw) if huff else raw), pos + n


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

# ---------------------------------------------------------------------------
# Huffman (RFC7541 Appendix B)
# ---------------------------------------------------------------------------


def huff_encode(data):
    bits = []
    for b in data:
        c, l = CODES[b], LENS[b]
        for i in range(l - 1, -1, -1):
            bits.append((c >> i) & 1)
    while len(bits) % 8:
        bits.append(1)
    out = bytearray()
    for i in range(0, len(bits), 8):
        v = 0
        for bit in bits[i:i + 8]:
            v = (v << 1) | bit
        out.append(v)
    return bytes(out)


class _Node(dict):
    pass


_ROOT = _Node()
for _sym in range(257):
    _node = _ROOT
    _c, _l = CODES[_sym], LENS[_sym]
    for _i in range(_l - 1, -1, -1):
        _bit = (_c >> _i) & 1
        _node = _node.setdefault(_bit, _Node())
    _node["sym"] = _sym


def huff_decode(data):
    out = bytearray()
    node = _ROOT
    for byte in data:
        for i in range(7, -1, -1):
            bit = (byte >> i) & 1
            if bit not in node:
                raise ValueError("bad huffman bit")
            node = node[bit]
            if "sym" in node:
                sym = node["sym"]
                if sym == 256:
                    raise ValueError("huffman EOS")
                out.append(sym)
                node = _ROOT
    return bytes(out)


def enc_str_huff(s):
    b = s if isinstance(s, bytes) else s.encode()
    enc = huff_encode(b)
    if len(enc) < 127:
        return bytes([0x80 | len(enc)]) + enc
    return enc_int(len(enc), 7, 0x80) + enc


def enc_literal_idx_name_huff(idx, value):
    return enc_int(idx, 4, 0x00) + enc_str_huff(value)


def enc_literal_incremental(name, value):
    """incremental indexing literal（name 原样 + value 原样）。"""
    return enc_int(0, 6, 0x40) + enc_str(name) + enc_str(value)


def enc_literal_incremental_idx(idx, value):
    return enc_int(idx, 6, 0x40) + enc_str(value)
