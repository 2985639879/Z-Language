#!/usr/bin/env python3
"""Minimal mock X11 server for runtime/test_x11.sh (M3-34).

Speaks just enough of the X11 wire protocol (local Unix socket) to validate the
Z runtime's X11 backend without a real X server:

  client setup (little-endian, MIT-MAGIC-COOKIE-1 auth) -> success reply with a
  minimal 24-bit TrueColor screen/visual/format; then it parses:
    CreateWindow, InternAtom (replies), CreateGC, ChangeProperty (WM_NAME /
    WM_PROTOCOLS), ChangeWindowAttributes (SelectInput event mask), MapWindow,
    PutImage (validates the center pixel) and DestroyWindow; after the first
    PutImage it sends Expose/ConfigureNotify/KeyPress/ButtonPress/ClientMessage
    (WM_DELETE_WINDOW) so the client can exercise event mapping.

Usage:
  python3 runtime/x11_mock.py --socket /tmp/.X11-unix/X99 --log /tmp/mock.log \
      --cookie 00112233445566778899aabbccddeeff --expect-pixel 0xFF112233 \
      --connections 1 [--timeout 20]

Exit 0 when every connection completed the expected request sequence and
validations; exit 1 on protocol/validation failure; exit 2 on setup error.
"""
import argparse
import os
import socket
import struct
import sys
import time

WM_NAME = 39          # predefined XA_WM_NAME
ATOM_ATOM = 4         # predefined XA_ATOM
EXPOSURE = 0x8000
STRUCTURE_NOTIFY = 0x20000
KEY_PRESS = 0x1
BUTTON_PRESS = 0x4


def u16(b, off):
    return struct.unpack_from("<H", b, off)[0]


def u32(b, off):
    return struct.unpack_from("<I", b, off)[0]


def p16(v):
    return struct.pack("<H", v & 0xFFFF)


def p32(v):
    return struct.pack("<I", v & 0xFFFFFFFF)


def pad4(n):
    return (n + 3) & ~3


class Mock:
    def __init__(self, args):
        self.args = args
        self.logf = open(args.log, "w", encoding="utf-8")
        self.next_atom = 100
        self.atoms = {}
        self.seq = 0
        self.failures = []

    def log(self, msg):
        print(msg, flush=True)
        self.logf.write(msg + "\n")
        self.logf.flush()

    def fail(self, msg):
        self.failures.append(msg)
        self.log("MOCK-ERROR: " + msg)

    # ---- setup handshake ----
    def handle_setup(self, conn):
        hdr = self.read_exact(conn, 12)
        order = hdr[0:1]
        major = u16(hdr, 2)
        minor = u16(hdr, 4)
        nlen = u16(hdr, 6)
        dlen = u16(hdr, 8)
        name = self.read_exact(conn, pad4(nlen))
        data = self.read_exact(conn, pad4(dlen))
        if order != b"l":
            self.fail("setup byte order is %r, expected little-endian 'l'" % order)
            return False
        if major != 11:
            self.fail("protocol major %d != 11" % major)
        auth_name = name[:nlen]
        cookie = data[:dlen]
        self.log("setup order=l version=%d.%d auth=%s cookie=%s"
                 % (major, minor, auth_name.decode("latin1"), cookie.hex()))
        if auth_name != b"MIT-MAGIC-COOKIE-1":
            self.fail("auth name %r is not MIT-MAGIC-COOKIE-1" % auth_name)
        if self.args.cookie and cookie.hex() != self.args.cookie:
            self.fail("cookie %s != expected %s" % (cookie.hex(), self.args.cookie))
        return self.send_setup_success(conn)

    def send_setup_success(self, conn):
        vendor = b"z-mock-x11"
        vendor_len = len(vendor)
        fmt = b""
        for depth, bpp in ((24, 32), (32, 32), (8, 8)):
            fmt += struct.pack("<BBB5s", depth, bpp, 32, b"")
        root_visual = 0x21
        depth_list = struct.pack("<BBH4s", 24, 0, 1, b"")
        visual = struct.pack("<IBBHIII4s", root_visual, 4, 8, 256, 0x00FF0000,
                             0x0000FF00, 0x000000FF, b"")
        screen = struct.pack(
            "<IIIIIHHHHHHIBBBB",
            0x1C0,        # root
            0x20,         # default colormap
            0x00FFFFFF,   # white
            0x00000000,   # black
            0,            # current input masks
            800, 600,     # pixels
            300, 200,     # mm
            1, 1,         # min/max maps
            root_visual,  # root visual
            0, 0, 24, 1,  # backing, save-unders, root depth, depths count
        )
        # struct above packs I*5 + H*6 + I + B*4 = 20+12+4+4 = 40 bytes
        body = struct.pack(
            "<IIIIHHBBBBBBBB4s",
            12101000,     # release number
            0x200000,     # resource id base
            0x1FFFFF,     # resource id mask
            256,          # motion buffer size
            vendor_len,   # vendor length
            65535,        # max request length
            1,            # number of screens
            3,            # number of formats
            0,            # image byte order LSB
            0,            # bitmap bit order LSB
            32,           # bitmap scanline unit
            32,           # bitmap scanline pad
            8,            # min keycode
            255,          # max keycode
            b"",
        ) + vendor + b"\x00" * (pad4(vendor_len) - vendor_len) + fmt + screen + depth_list + visual
        length = pad4(len(body)) // 4
        header = struct.pack("<BBHHH", 1, 0, 11, 0, length)
        conn.sendall(header + body)
        self.log("setup reply: screens=1 formats=3 depth=24 visual=0x%x masks=RGB" % root_visual)
        return True

    # ---- io ----
    def read_exact(self, conn, n):
        buf = b""
        while len(buf) < n:
            chunk = conn.recv(n - len(buf))
            if not chunk:
                raise ConnectionError("client closed during %d-byte read" % n)
            buf += chunk
        return buf

    def send_event(self, conn, ev):
        assert len(ev) == 32, len(ev)
        self.seq = (self.seq + 1) & 0xFFFF
        ev = bytearray(ev)
        struct.pack_into("<H", ev, 2, self.seq)
        conn.sendall(bytes(ev))

    def send_reply(self, conn, payload):
        self.seq = (self.seq + 1) & 0xFFFF
        rep = bytearray(32)
        rep[0] = 1
        struct.pack_into("<H", rep, 2, self.seq)
        # X11 replies carry the payload after the 8-byte reply header (offset 8).
        rep[8:8 + len(payload)] = payload
        conn.sendall(bytes(rep))

    # ---- requests ----
    def send_expose(self, conn, window):
        ev = bytearray(32)
        ev[0] = 12
        struct.pack_into("<I", ev, 4, window)
        struct.pack_into("<HHHH", ev, 8, 0, 0, self.win_w, self.win_h)
        struct.pack_into("<H", ev, 16, 0)
        self.send_event(conn, ev)
        self.log("send Expose window=0x%x %dx%d" % (window, self.win_w, self.win_h))

    def send_configure(self, conn, window, w, h, x=0, y=0):
        ev = bytearray(32)
        ev[0] = 22
        struct.pack_into("<I", ev, 4, 0)          # event
        struct.pack_into("<I", ev, 8, window)     # window
        struct.pack_into("<I", ev, 12, 0)         # above
        struct.pack_into("<H", ev, 16, x)
        struct.pack_into("<H", ev, 18, y)
        struct.pack_into("<H", ev, 20, w)
        struct.pack_into("<H", ev, 22, h)
        struct.pack_into("<H", ev, 24, 0)         # border width
        ev[26] = 0                                # override redirect
        self.send_event(conn, ev)
        self.log("send ConfigureNotify window=0x%x %dx%d" % (window, w, h))

    def send_key(self, conn, window, keycode):
        ev = bytearray(32)
        ev[0] = 2
        ev[1] = keycode & 0xFF
        struct.pack_into("<I", ev, 4, 0)          # time
        struct.pack_into("<I", ev, 8, self.root)  # root
        struct.pack_into("<I", ev, 12, window)    # event
        struct.pack_into("<I", ev, 16, 0)         # child
        struct.pack_into("<H", ev, 20, 0)         # root x
        struct.pack_into("<H", ev, 22, 0)         # root y
        struct.pack_into("<H", ev, 24, 0)         # event x
        struct.pack_into("<H", ev, 26, 0)         # event y
        struct.pack_into("<H", ev, 28, 0)         # state
        ev[30] = 1                                # same screen
        self.send_event(conn, ev)
        self.log("send KeyPress keycode=%d" % keycode)

    def send_button(self, conn, window, x, y, button=1):
        ev = bytearray(32)
        ev[0] = 4
        ev[1] = button & 0xFF
        struct.pack_into("<I", ev, 4, 0)          # time
        struct.pack_into("<I", ev, 8, self.root)  # root
        struct.pack_into("<I", ev, 12, window)    # event
        struct.pack_into("<I", ev, 16, 0)         # child
        struct.pack_into("<H", ev, 20, 0)         # root x
        struct.pack_into("<H", ev, 22, 0)         # root y
        struct.pack_into("<H", ev, 24, x)         # event x (window-relative)
        struct.pack_into("<H", ev, 26, y)         # event y
        struct.pack_into("<H", ev, 28, 0)         # state
        ev[30] = 1                                # same screen
        self.send_event(conn, ev)
        self.log("send ButtonPress x=%d y=%d button=%d" % (x, y, button))

    def send_delete(self, conn, window):
        ev = bytearray(32)
        ev[0] = 33
        ev[1] = 32  # format
        struct.pack_into("<II", ev, 4, window, self.wm_protocols)
        struct.pack_into("<IIIII", ev, 12, self.wm_delete, 0, 0, 0, 0)
        self.send_event(conn, ev)
        self.log("send ClientMessage WM_DELETE_WINDOW window=0x%x" % window)

    def handle_connection(self, conn):
        if not self.handle_setup(conn):
            return False
        created = False
        mapped = False
        wm_name_seen = False
        wm_protocols_seen = False
        select_seen = False
        putimage_count = 0
        self.center_validated = False
        destroyed = False
        self.root = 0x1C0
        self.win_w = 0
        self.win_h = 0
        self.window = 0
        conn.settimeout(self.args.timeout)
        try:
            while True:
                hdr = self.read_exact(conn, 4)
                opcode = hdr[0]
                extra = (u16(hdr, 2) - 1) * 4
                if extra < 0:
                    self.fail("request length < 1 (opcode %d)" % opcode)
                    return False
                body = self.read_exact(conn, extra) if extra else b""
                if opcode == 1:  # CreateWindow
                    wid = u32(body, 0)
                    parent = u32(body, 4)
                    x = u16(body, 8)
                    y = u16(body, 10)
                    w = u16(body, 12)
                    h = u16(body, 14)
                    border = u16(body, 16)
                    cls = u16(body, 18)
                    visual = u32(body, 20)
                    mask = u32(body, 24)
                    self.window = wid
                    self.win_w, self.win_h = w, h
                    created = True
                    self.log("CreateWindow wid=0x%x parent=0x%x %dx%d+%d+%d border=%d "
                             "class=%d visual=0x%x value_mask=0x%x"
                             % (wid, parent, w, h, x, y, border, cls, visual, mask))
                    if parent != self.root:
                        self.fail("window parent 0x%x != root 0x%x" % (parent, self.root))
                    if cls != 1:
                        self.fail("window class %d != InputOutput(1)" % cls)
                    if w != self.args.width or h != self.args.height:
                        self.fail("window size %dx%d != %dx%d"
                                  % (w, h, self.args.width, self.args.height))
                elif opcode == 16:  # InternAtom
                    nlen = u16(body, 0)
                    name = body[4:4 + nlen].decode("latin1")
                    atom = self.next_atom
                    self.next_atom += 1
                    self.atoms[name] = atom
                    if name == "WM_DELETE_WINDOW":
                        self.wm_delete = atom
                    elif name == "WM_PROTOCOLS":
                        self.wm_protocols = atom
                    self.log("InternAtom '%s' -> %d" % (name, atom))
                    self.send_reply(conn, p32(atom))
                elif opcode == 55:  # CreateGC
                    cid = u32(body, 0)
                    drawable = u32(body, 4)
                    self.log("CreateGC gc=0x%x drawable=0x%x" % (cid, drawable))
                    self.gc = cid
                elif opcode == 18:  # ChangeProperty
                    window = u32(body, 0)
                    prop = u32(body, 4)
                    ptype = u32(body, 8)
                    fmt = body[12]
                    n = u32(body, 16)
                    raw = body[20:20 + (n if fmt == 8 else n * 4)]
                    if prop == WM_NAME:
                        wm_name_seen = True
                        title = raw[:n].decode("utf-8", "replace") if fmt == 8 else "?"
                        self.log("ChangeProperty WM_NAME title=%r type_atom=%d format=%d"
                                 % (title, ptype, fmt))
                        if fmt != 8:
                            self.fail("WM_NAME format %d != 8" % fmt)
                    elif prop == self.wm_protocols:
                        wm_protocols_seen = True
                        value = u32(raw, 0) if len(raw) >= 4 else 0
                        self.log("ChangeProperty WM_PROTOCOLS=0x%x" % value)
                        if fmt != 32:
                            self.fail("WM_PROTOCOLS format %d != 32" % fmt)
                        if value != self.wm_delete:
                            self.fail("WM_PROTOCOLS does not contain WM_DELETE_WINDOW")
                    else:
                        self.log("ChangeProperty prop=%d type=%d fmt=%d n=%d" % (prop, ptype, fmt, n))
                elif opcode == 2:  # ChangeWindowAttributes (SelectInput)
                    window = u32(body, 0)
                    mask = u32(body, 4)
                    value = u32(body, 8)
                    if mask == 0x800:
                        select_seen = True
                        self.log("SelectInput window=0x%x event_mask=0x%x" % (window, value))
                        need = EXPOSURE | STRUCTURE_NOTIFY | KEY_PRESS | BUTTON_PRESS
                        if (value & need) != need:
                            self.fail("event mask 0x%x missing required 0x%x" % (value, need))
                    else:
                        self.log("ChangeWindowAttributes mask=0x%x" % mask)
                elif opcode == 8:  # MapWindow
                    window = u32(body, 0)
                    mapped = True
                    self.log("MapWindow window=0x%x" % window)
                    self.send_expose(conn, window)
                    self.send_configure(conn, window, self.win_w, self.win_h)
                elif opcode == 72:  # PutImage
                    drawable = u32(body, 0)
                    gc = u32(body, 4)
                    w = u16(body, 8)
                    h = u16(body, 10)
                    dstx = u16(body, 12)
                    dsty = u16(body, 14)
                    left_pad = body[16]
                    depth = body[17]
                    data = body[20:]
                    putimage_count += 1
                    bpp_bytes = 4
                    row_bytes = pad4(w * bpp_bytes)
                    if len(data) < row_bytes * h:
                        self.fail("PutImage truncated: %d bytes < %d" % (len(data), row_bytes * h))
                    cx, cy = self.win_w // 2, self.win_h // 2
                    self.log("PutImage drawable=0x%x gc=0x%x %dx%d+%d+%d depth=%d"
                             % (drawable, gc, w, h, dstx, dsty, depth))
                    if not mapped:
                        self.fail("PutImage before MapWindow")
                    if w != self.win_w:
                        self.fail("PutImage width %d != window %d" % (w, self.win_w))
                    if (dstx, dsty) != (0, 0) and dsty + h > self.win_h:
                        self.fail("PutImage band outside the window")
                    if depth != 24:
                        self.fail("PutImage depth %d != 24" % depth)
                    # Validate the pixel at the window centre (may be in any band).
                    if dsty <= cy < dsty + h:
                        off = (cy - dsty) * row_bytes + cx * bpp_bytes
                        pixel = u32(data, off) if len(data) >= off + 4 else 0
                        expected = self.args.expect_pixel
                        exp_rgb = (((expected >> 16) & 0xFF) << 16 |
                                   ((expected >> 8) & 0xFF) << 8 | (expected & 0xFF))
                        self.center_validated = True
                        self.log("center_pixel=0x%06x (expected 0x%06x)"
                                 % (pixel & 0xFFFFFF, exp_rgb))
                        if (pixel & 0xFFFFFF) != exp_rgb:
                            self.fail("PutImage center pixel 0x%06x != expected 0x%06x"
                                      % (pixel & 0xFFFFFF, exp_rgb))
                    if putimage_count == 1:
                        self.send_key(conn, drawable, self.args.keycode)
                        self.send_button(conn, drawable, self.args.mouse_x, self.args.mouse_y)
                        self.send_delete(conn, drawable)
                elif opcode == 4:  # DestroyWindow
                    window = u32(body, 0)
                    destroyed = True
                    self.log("DestroyWindow window=0x%x" % window)
                    break
                else:
                    self.log("unknown opcode %d (len=%d)" % (opcode, len(body)))
        except (ConnectionError, socket.timeout, struct.error) as exc:
            self.fail("connection error: %s" % exc)
        finally:
            try:
                conn.close()
            except OSError:
                pass
        self.log("connection summary: created=%s mapped=%s wm_name=%s wm_protocols=%s "
                 "select=%s putimage=%d destroyed=%s"
                 % (created, mapped, wm_name_seen, wm_protocols_seen, select_seen,
                    putimage_count, destroyed))
        for name, ok in (("CreateWindow", created), ("MapWindow", mapped),
                         ("WM_NAME", wm_name_seen), ("WM_PROTOCOLS", wm_protocols_seen),
                         ("SelectInput", select_seen), ("PutImage", putimage_count > 0),
                         ("PutImage center pixel", self.center_validated),
                         ("DestroyWindow", destroyed)):
            if not ok:
                self.fail("missing request: " + name)
        return not self.failures

    def run(self):
        sockdir = os.path.dirname(self.args.socket)
        if sockdir and not os.path.isdir(sockdir):
            os.makedirs(sockdir, exist_ok=True)
        try:
            os.unlink(self.args.socket)
        except FileNotFoundError:
            pass
        srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        srv.bind(self.args.socket)
        srv.listen(4)
        srv.settimeout(self.args.timeout)
        self.log("mock listening on %s (connections=%d expect_pixel=0x%08x)"
                 % (self.args.socket, self.args.connections, self.args.expect_pixel))
        try:
            for i in range(self.args.connections):
                conn, _ = srv.accept()
                self.log("=== connection %d accepted ===" % (i + 1))
                self.handle_connection(conn)
                self.log("=== connection %d done (failures=%d) ===" % (i + 1, len(self.failures)))
        except socket.timeout:
            self.log("MOCK-ERROR: accept timed out")
            self.failures.append("accept timeout")
        finally:
            srv.close()
            try:
                os.unlink(self.args.socket)
            except FileNotFoundError:
                pass
        ok = not self.failures
        self.log("mock result: %s" % ("PASS" if ok else "FAIL"))
        self.logf.close()
        return 0 if ok else 1


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--socket", default="/tmp/.X11-unix/X99")
    ap.add_argument("--log", default="/tmp/x11_mock.log")
    ap.add_argument("--cookie", default="")
    ap.add_argument("--expect-pixel", default="0xFF112233")
    ap.add_argument("--width", type=int, default=120)
    ap.add_argument("--height", type=int, default=80)
    ap.add_argument("--keycode", type=int, default=65)
    ap.add_argument("--mouse-x", type=int, default=7)
    ap.add_argument("--mouse-y", type=int, default=9)
    ap.add_argument("--connections", type=int, default=1)
    ap.add_argument("--timeout", type=float, default=20.0)
    args = ap.parse_args()
    args.expect_pixel = int(args.expect_pixel, 0)
    try:
        return Mock(args).run()
    except OSError as exc:
        print("mock: setup error: %s" % exc, file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
