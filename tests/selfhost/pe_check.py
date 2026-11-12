#!/usr/bin/env python3
"""PE/COFF 结构校验：验证 Z 后端产出的 .exe（**不做运行验证**——本仓库没有 Windows 主机）。

检查项：MZ / PE 签名 / 机器类型 x86-64 / PE32+ / 控制台子系统 / .text 与 .rdata /
入口落在 .text 内 / 导入表指向 kernel32.dll!ExitProcess / IAT 位置 /
代码尾部存在 `mov ecx,eax; call [rip+IAT]` 的退出序列且目标 = IAT。
"""
import struct
import sys

d = open(sys.argv[1], "rb").read()
assert d[:2] == b"MZ", "no MZ"
e = struct.unpack_from("<I", d, 0x3C)[0]
assert d[e:e + 4] == b"PE\x00\x00", "no PE sig"
assert struct.unpack_from("<H", d, e + 4)[0] == 0x8664, "machine != x86-64"
nsec = struct.unpack_from("<H", d, e + 6)[0]
oh = e + 24
assert struct.unpack_from("<H", d, oh)[0] == 0x20B, "not PE32+"
entry = struct.unpack_from("<I", d, oh + 16)[0]
assert struct.unpack_from("<H", d, oh + 68)[0] == 3, "subsystem != console"
sh = oh + struct.unpack_from("<H", d, e + 20)[0]
secs = {}
for k in range(nsec):
    nm = d[sh + k * 40:sh + k * 40 + 8].rstrip(b"\x00").decode()
    vsz, va, rsz, roff = struct.unpack_from("<IIII", d, sh + k * 40 + 8)
    secs[nm] = (va, vsz, roff, rsz)
assert ".text" in secs and ".rdata" in secs, "missing sections"
va, vsz, roff, rsz = secs[".text"]
assert va <= entry < va + vsz, "entry not inside .text"
imp_rva, _ = struct.unpack_from("<II", d, oh + 112 + 8)
iat_rva, _ = struct.unpack_from("<II", d, oh + 112 + 12 * 8)


def rva2off(r):
    for name, (sva, svsz, sroff, srsz) in secs.items():
        if sva <= r < sva + max(svsz, srsz):
            return sroff + (r - sva)
    return None


o = rva2off(imp_rva)
assert o is not None, "import dir not mapped"
oft, _ts, _fc, name, ft = struct.unpack_from("<IIIII", d, o)
no = rva2off(name)
assert d[no:d.index(b"\x00", no)] == b"kernel32.dll", "import dll"
ilt = rva2off(oft)
imports = []
for k in range(8):
    ent = struct.unpack_from("<Q", d, ilt + k * 8)[0]
    if ent == 0:
        break
    hn = rva2off(ent & 0x7FFFFFFF)
    imports.append(d[hn + 2:d.index(b"\x00", hn + 2)])
assert b"ExitProcess" in imports, "ExitProcess import missing"
assert b"GetStdHandle" in imports, "GetStdHandle import missing"
assert b"WriteFile" in imports, "WriteFile import missing"
assert rva2off(ft) == rva2off(iat_rva), "IAT location"
code = d[roff:roff + rsz]
base = va  # 代码缓冲区偏移 0 对应 RVA va
i = code.find(b"\x89\xc1\xff\x15")
assert i >= 0, "no ExitProcess call in code"
disp = struct.unpack_from("<i", code, i + 4)[0]
target = base + i + 8 + disp
assert target == iat_rva, "exit call does not target IAT (0x%x vs 0x%x)" % (target, iat_rva)
# 若给了期望字符串，验证 `lea rdx,[rip+str]` 指向 .text 内的该字符串
if len(sys.argv) > 2:
    want = sys.argv[2].encode()
    j = code.find(b"\x48\x8d\x15")
    assert j >= 0, "no lea rdx in code"
    dsp = struct.unpack_from("<i", code, j + 3)[0]
    s_target = base + j + 7 + dsp
    s_off = s_target - base
    assert code[s_off:s_off + len(want)] == want, "string not found at lea target: %r" % code[s_off:s_off + 16]
print("PE ok: entry=0x%x call->0x%x iat=0x%x imports=%s" % (
    entry, target, iat_rva, [i.decode() for i in imports]))
