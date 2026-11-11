#!/usr/bin/env python3
"""Minimal PE32+ import-table reader for the Windows GUI gate.

Usage: pe_imports.py <file.exe>   -> prints "DLL <name>" and "API <name>" lines.
Exits 1 when the file is not a PE32+ x86-64 image.
"""
import struct
import sys


def parse(path):
    d = open(path, "rb").read()
    if d[:2] != b"MZ":
        raise SystemExit("not a PE (missing MZ)")
    pe = struct.unpack_from("<I", d, 0x3C)[0]
    if d[pe:pe + 4] != b"PE\0\0":
        raise SystemExit("not a PE (missing PE\\0\\0)")
    machine = struct.unpack_from("<H", d, pe + 4)[0]
    nsec = struct.unpack_from("<H", d, pe + 6)[0]
    optsz = struct.unpack_from("<H", d, pe + 20)[0]
    base = pe + 24
    magic = struct.unpack_from("<H", d, base)[0]
    if machine != 0x8664:
        raise SystemExit("machine is 0x%x, expected 0x8664 (x86-64)" % machine)
    if magic != 0x20B:
        raise SystemExit("optional magic is 0x%x, expected 0x20b (PE32+)" % magic)
    dd = base + 112
    imp_rva = struct.unpack_from("<I", d, dd + 8)[0]
    secs = []
    so = base + optsz
    for i in range(nsec):
        o = so + i * 40
        vsz, va, rsz, ra = struct.unpack_from("<IIII", d, o + 8)
        secs.append((va, vsz, ra, rsz))

    def rva2off(rva):
        for va, vsz, ra, rsz in secs:
            if va <= rva < va + max(vsz, rsz):
                return ra + (rva - va)
        return None

    off = rva2off(imp_rva)
    dlls, funcs = [], []
    while off and True:
        ent = d[off:off + 20]
        if len(ent) < 20 or ent == b"\0" * 20:
            break
        oft, ts, fc, name_rva, iat = struct.unpack("<IIIII", ent)
        if name_rva:
            no = rva2off(name_rva)
            dlls.append(d[no:d.index(b"\0", no)].decode())
        t = rva2off(oft or iat)
        while t:
            v = struct.unpack_from("<Q", d, t)[0]
            if v == 0:
                break
            if not (v >> 63):
                no = rva2off(v & 0x7FFFFFFF)
                if no:
                    funcs.append(d[no + 2:d.index(b"\0", no + 2)].decode(errors="replace"))
            t += 8
        off += 20
    return dlls, funcs


dlls, funcs = parse(sys.argv[1])
for name in dlls:
    print("DLL " + name)
for name in sorted(set(funcs)):
    print("API " + name)
