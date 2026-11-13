#!/usr/bin/env python3
"""PE32+ **深度**结构校验（在 tests/wingui/pe_imports.py 之外加的一层）。

`pe_imports.py` 只回答「导入表里有哪些 DLL / 函数」；本文件回答「PE 结构本身是不是
自洽的、能不能被 Windows 加载器按它声明的样子装载」。容器里没有 Windows，所以这里
全部是**静态**判据，但每一条都是真实存在的失败模式（手写 PE 写出器 / 链接器参数
回归时的经典坏法），而不是「读一遍再原样打印」。

## 断言（id 稳定，脚本按 id 断言）

| id | 断言 | 能抓到的回归 |
|---|---|---|
| `D1` import-dir-in-rdata | 导入目录 RVA 落在 `.rdata` **内**，整个描述符表（到 20 字节全零终止符为止）也在 `.rdata` 内；每个描述符的 `Name` / `OriginalFirstThunk` / `FirstThunk` RVA 同样在 `.rdata` 内 | 导入目录被搬到别的节（或超出 `.rdata` 末尾）→ 加载器读越界/读到垃圾，进程起不来 |
| `D2` iat-hint-name | 每个 DLL 的 IAT 块在 `.rdata` 内；镜像**未绑定**（IAT 槽 == ILT 槽；被绑定过则槽里是绝对地址）；每个槽指向的 hint/name 记录（2 字节 hint + NUL 结尾名字）落在 `.rdata` 的**文件数据**范围内，名字非空且可打印 | IAT 槽指向空/越界 RVA、IAT 与 ILT 不一致、链接后 hint/name 被截断 |
| `D3` section-map | `SizeOfHeaders` 不大于第一个有数据的节的 Raw 偏移；每节 `RawPtr+SizeOfRawData` 在文件内；各节 Raw 区间互不重叠；每节的**虚拟**范围覆盖它的**原始**数据（`align(VirtualSize) >= align(SizeOfRawData)`）；`SizeOfImage` 覆盖所有节且按 `SectionAlignment` 对齐 | 数据写进了超出 VirtualSize 的区域（加载器只映射虚拟范围 → 写入的数据丢失）、`SizeOfImage` 算小、节被截断 |
| `D4` entry-prologue | 入口 RVA 落在**可执行**节内；允许最多 3 跳 `jmp rel32`（thunk）；第一条指令是已知的函数序言形态（`push rbp` / `push rbx,rsi,rdi,r12-r15` / `sub rsp,imm` / `mov rbp,rsp` / `endbr64`+序言），且不是 `int3`/`00` 填充 | 入口指向填充区或数据节（`entry not inside .text` 只查了「在 .text 里」，管不住指向 `.text` 尾部填充的情况） |

## 用法

```text
pe_deep.py <file.exe>                        # 跑 D1..D4，成功打印 "PE-DEEP ok ..."，失败打印 FAIL Dn 并以 1 退出
pe_deep.py --iat-calls <file.exe> <dll> <sym>  # 打印该符号 IAT 槽在 .text 里的取址点数量：
                                             #   calls=<直接 call [rip+slot]> loads=<mov reg,[rip+slot]> total=<和>
pe_deep.py --selftest <file.exe>              # 在**临时副本**上做 4 处字节篡改，逐个断言
                                             #   被对应的 D 断言抓到（证明断言不是空转）；不碰仓库里的文件
```

只读文件；除了 `--selftest` 的临时副本（写在 `tempfile.mkdtemp()` 里，退出即删）
之外不写任何东西。
"""
import os
import shutil
import struct
import sys
import tempfile

IMAGE_SCN_MEM_EXECUTE = 0x20000000
IMAGE_SCN_MEM_READ = 0x40000000
IMAGE_SCN_CNT_CODE = 0x00000020


class Fail(Exception):
    def __init__(self, id_, msg):
        super().__init__(msg)
        self.id = id_
        self.msg = msg


def align_up(v, a):
    return (v + a - 1) // a * a


class PE:
    def __init__(self, path):
        self.path = path
        self.d = bytearray(open(path, "rb").read())
        d = self.d
        if d[:2] != b"MZ":
            raise Fail("H0", "not a PE (missing MZ)")
        self.e = struct.unpack_from("<I", d, 0x3C)[0]
        if d[self.e:self.e + 4] != b"PE\0\0":
            raise Fail("H0", "not a PE (missing PE signature)")
        self.machine = struct.unpack_from("<H", d, self.e + 4)[0]
        self.nsec = struct.unpack_from("<H", d, self.e + 6)[0]
        self.optsz = struct.unpack_from("<H", d, self.e + 20)[0]
        self.oh = self.e + 24
        if struct.unpack_from("<H", d, self.oh)[0] != 0x20B:
            raise Fail("H0", "not PE32+ (magic != 0x20b)")
        if self.machine != 0x8664:
            raise Fail("H0", "machine != x86-64")
        self.entry = struct.unpack_from("<I", d, self.oh + 16)[0]
        self.sect_align = struct.unpack_from("<I", d, self.oh + 32)[0]
        self.file_align = struct.unpack_from("<I", d, self.oh + 36)[0]
        self.size_of_image = struct.unpack_from("<I", d, self.oh + 56)[0]
        self.size_of_headers = struct.unpack_from("<I", d, self.oh + 60)[0]
        self.dd = self.oh + 112
        self.secs = []
        so = self.oh + self.optsz
        for i in range(self.nsec):
            o = so + i * 40
            nm = d[o:o + 8].rstrip(b"\0").decode("latin-1")
            vsz, va, rsz, ra = struct.unpack_from("<IIII", d, o + 8)
            ch = struct.unpack_from("<I", d, o + 36)[0]
            self.secs.append({"name": nm, "va": va, "vsz": vsz, "ra": ra, "rsz": rsz, "ch": ch})

    # -- 目录 / 节 helpers -------------------------------------------------
    def dir(self, i):
        return struct.unpack_from("<II", self.d, self.dd + i * 8)

    def sec(self, name):
        for s in self.secs:
            if s["name"] == name:
                return s
        return None

    def rva2off(self, rva, raw_only=False):
        """RVA -> 文件偏移。raw_only=True 时只接受落在该节**文件数据**内的 RVA。"""
        for s in self.secs:
            end = s["va"] + (s["rsz"] if raw_only else max(s["vsz"], s["rsz"]))
            if s["va"] <= rva < end:
                return s["ra"] + (rva - s["va"])
        return None

    def sec_of(self, rva):
        for s in self.secs:
            if s["va"] <= rva < s["va"] + max(s["vsz"], s["rsz"]):
                return s
        return None

    def cstr(self, rva, sec):
        """读 .rdata 里 NUL 结尾的字符串，越界即失败。"""
        off = self.rva2off(rva, raw_only=True)
        if off is None:
            return None
        limit = sec["ra"] + sec["rsz"]
        end = self.d.find(b"\0", off, limit)
        if end < 0:
            return None
        return bytes(self.d[off:end])

    # -- 导入表遍历 --------------------------------------------------------
    def descriptors(self):
        out = []
        rva, size = self.dir(1)  # 1 = import directory
        off = self.rva2off(rva)
        if off is None:
            return out
        for k in range(size // 20 + 1):
            ent = bytes(self.d[off + k * 20:off + k * 20 + 20])
            if len(ent) < 20 or ent == b"\0" * 20:
                break
            oft, ts, fc, name, iat = struct.unpack("<IIIII", ent)
            out.append({"index": k, "oft": oft, "iat": iat, "name_rva": name,
                        "name": self.dllname(name)})
        return out

    def dllname(self, rva):
        sec = self.sec_of(rva)
        if sec is None:
            return "?"
        b = self.cstr(rva, sec)
        return "?" if b is None else b.decode("latin-1")

    def thunks(self, desc):
        """返回 (ilt_slots, iat_slots, names)；名字从 ILT 的 hint/name 读。"""
        rva = desc["oft"] or desc["iat"]
        off = self.rva2off(rva)
        if off is None:
            return None
        ilt, iat, names = [], [], []
        for k in range(4096):
            ilt.append(struct.unpack_from("<Q", self.d, off + k * 8)[0])
            ioff = self.rva2off(desc["iat"] + k * 8)
            iat.append(0 if ioff is None else struct.unpack_from("<Q", self.d, ioff)[0])
            if ilt[-1] == 0:
                break
            if ilt[-1] >> 63:
                names.append("#ord")
            else:
                sec = self.sec_of(ilt[-1] & 0x7FFFFFFF)
                b = None if sec is None else self.cstr((ilt[-1] & 0x7FFFFFFF) + 2, sec)
                names.append("?" if b is None else b.decode("latin-1"))
        return ilt, iat, names

    def iat_slot_rva(self, dll, sym):
        for desc in self.descriptors():
            if desc["name"].lower() != dll.lower():
                continue
            t = self.thunks(desc)
            if t is None:
                continue
            ilt, _iat, names = t
            for k, nm in enumerate(names):
                if nm == sym:
                    return desc["iat"] + k * 8
        return None


# ---------------------------------------------------------------------------
# D1：导入目录必须整体落在 .rdata 内
# ---------------------------------------------------------------------------
def check_d1(pe):
    rd = pe.sec(".rdata")
    if rd is None:
        raise Fail("D1", "no .rdata section")
    if not (rd["ch"] & IMAGE_SCN_MEM_READ):
        raise Fail("D1", ".rdata is not readable (characteristics 0x%x)" % rd["ch"])
    imp_rva, imp_size = pe.dir(1)
    if imp_rva == 0 or imp_size == 0:
        raise Fail("D1", "import directory is empty (rva=0x%x size=0x%x)" % (imp_rva, imp_size))
    rd_lo, rd_hi = rd["va"], rd["va"] + max(rd["vsz"], rd["rsz"])
    if not (rd_lo <= imp_rva < rd_hi):
        raise Fail("D1", "import dir RVA 0x%x is outside .rdata [0x%x,0x%x)" % (imp_rva, rd_lo, rd_hi))
    if imp_rva + imp_size > rd_hi:
        raise Fail("D1", "import dir [0x%x,0x%x) runs past .rdata end 0x%x"
                   % (imp_rva, imp_rva + imp_size, rd_hi))
    if pe.rva2off(imp_rva, raw_only=True) is None:
        raise Fail("D1", "import dir RVA 0x%x is beyond .rdata raw data" % imp_rva)
    descs = pe.descriptors()
    if not descs:
        raise Fail("D1", "no import descriptors parsed")
    for desc in descs:
        for field, label in (("name_rva", "Name"), ("oft", "OriginalFirstThunk"), ("iat", "FirstThunk")):
            rva = desc[field]
            if rva == 0:
                raise Fail("D1", "%s: %s RVA is 0" % (desc["name"], label))
            if pe.rva2off(rva, raw_only=True) is None:
                raise Fail("D1", "%s: %s RVA 0x%x is outside every section's raw data"
                           % (desc["name"], label, rva))
            if pe.sec_of(rva) is not rd:
                raise Fail("D1", "%s: %s RVA 0x%x is in %s, not .rdata"
                           % (desc["name"], label, rva, pe.sec_of(rva)["name"]))
    return "%d DLL descriptors, all Name/ILT/IAT RVAs inside .rdata [0x%x,0x%x)" % (
        len(descs), rd_lo, rd_hi)


# ---------------------------------------------------------------------------
# D2：IAT 槽必须指向 .rdata 内合法的 hint/name 记录（镜像未绑定）
# ---------------------------------------------------------------------------
def check_d2(pe):
    rd = pe.sec(".rdata")
    descs = pe.descriptors()
    if not descs:
        raise Fail("D2", "no import descriptors")
    total = 0
    for desc in descs:
        t = pe.thunks(desc)
        if t is None:
            raise Fail("D2", "%s: ILT RVA 0x%x not mapped" % (desc["name"], desc["oft"]))
        ilt, iat, names = t
        n = len(names)
        if n == 0:
            raise Fail("D2", "%s: empty thunk table" % desc["name"])
        iat_lo = desc["iat"]
        iat_hi = desc["iat"] + n * 8
        if pe.sec_of(iat_lo) is not rd or pe.rva2off(iat_hi - 1, raw_only=True) is None:
            raise Fail("D2", "%s: IAT [0x%x,0x%x) is not inside .rdata raw data"
                       % (desc["name"], iat_lo, iat_hi))
        for k in range(n):
            ilt_v, iat_v = ilt[k], iat[k]
            if iat_v != ilt_v:
                raise Fail("D2", "%s[%d] IAT 0x%x != ILT 0x%x (image looks bound, or IAT/ILT desynced)"
                           % (desc["name"], k, iat_v, ilt_v))
            if ilt_v >> 63:
                continue  # 序号导入：没有 hint/name 记录，跳过
            hn = ilt_v & 0x7FFFFFFF
            if pe.sec_of(hn) is not rd:
                raise Fail("D2", "%s[%d] hint/name RVA 0x%x is not inside .rdata"
                           % (desc["name"], k, hn))
            if pe.rva2off(hn + 2, raw_only=True) is None:
                raise Fail("D2", "%s[%d] hint/name RVA 0x%x has no hint bytes in .rdata"
                           % (desc["name"], k, hn))
            nm = pe.cstr(hn + 2, rd)
            if nm is None:
                raise Fail("D2", "%s[%d] hint/name at 0x%x is unterminated / out of .rdata raw data"
                           % (desc["name"], k, hn))
            if len(nm) == 0:
                raise Fail("D2", "%s[%d] empty symbol name at 0x%x" % (desc["name"], k, hn))
            if any(c < 0x20 or c > 0x7E for c in nm):
                raise Fail("D2", "%s[%d] non-printable symbol name %r at 0x%x"
                           % (desc["name"], k, nm[:16], hn))
            total += 1
    return "%d named IAT slots, each unbound and pointing at an in-.rdata hint/name record" % total


# ---------------------------------------------------------------------------
# D3：节映射自洽（虚拟范围覆盖写入的数据 / SizeOfImage 覆盖全部节）
# ---------------------------------------------------------------------------
def check_d3(pe):
    fa, sa = pe.file_align, pe.sect_align
    if fa == 0 or sa == 0:
        raise Fail("D3", "FileAlignment/SectionAlignment is 0")
    raw = [s for s in pe.secs if s["rsz"] > 0]
    if not raw:
        raise Fail("D3", "no section carries raw data")
    first_raw = min(s["ra"] for s in raw)
    if pe.size_of_headers > first_raw:
        raise Fail("D3", "SizeOfHeaders 0x%x > first section raw offset 0x%x"
                   % (pe.size_of_headers, first_raw))
    for s in raw:
        if s["ra"] + s["rsz"] > len(pe.d):
            raise Fail("D3", "%s raw [0x%x,0x%x) runs past end of file (0x%x)"
                       % (s["name"], s["ra"], s["ra"] + s["rsz"], len(pe.d)))
        # 虚拟范围必须覆盖被写进去的原始数据（否则加载器只映射 vsz，尾部数据丢失）
        if align_up(s["vsz"], sa) < align_up(s["rsz"], sa):
            raise Fail("D3", "%s VirtualSize 0x%x does not cover SizeOfRawData 0x%x"
                       % (s["name"], s["vsz"], s["rsz"]))
    ordered = sorted(raw, key=lambda s: s["ra"])
    for a, b in zip(ordered, ordered[1:]):
        if a["ra"] + a["rsz"] > b["ra"]:
            raise Fail("D3", "raw data of %s [0x%x,0x%x) overlaps %s raw 0x%x"
                       % (a["name"], a["ra"], a["ra"] + a["rsz"], b["name"], b["ra"]))
    need = 0
    for s in pe.secs:
        need = max(need, s["va"] + align_up(max(s["vsz"], s["rsz"]), sa))
    if pe.size_of_image < need:
        raise Fail("D3", "SizeOfImage 0x%x does not cover last mapped byte 0x%x"
                   % (pe.size_of_image, need))
    if pe.size_of_image % sa != 0:
        raise Fail("D3", "SizeOfImage 0x%x is not SectionAlignment(0x%x) aligned"
                   % (pe.size_of_image, sa))
    return "%d sections mapped, SizeOfImage 0x%x covers 0x%x" % (len(pe.secs), pe.size_of_image, need)


# ---------------------------------------------------------------------------
# D4：入口点第一条指令必须是合法的函数序言
# ---------------------------------------------------------------------------
PROLOGUES = {
    b"\x55": "push rbp",
    b"\x53": "push rbx",
    b"\x56": "push rsi",
    b"\x57": "push rdi",
    b"\x41\x54": "push r12",
    b"\x41\x55": "push r13",
    b"\x41\x56": "push r14",
    b"\x41\x57": "push r15",
    b"\x48\x83\xec": "sub rsp,imm8",
    b"\x48\x81\xec": "sub rsp,imm32",
    b"\x48\x89\xe5": "mov rbp,rsp",
    b"\x48\x8d\x25": "lea rsp,[rip+disp]",
}


def check_d4(pe):
    if pe.entry == 0:
        raise Fail("D4", "AddressOfEntryPoint is 0")
    hops = 0
    entry = pe.entry
    while True:
        sec = pe.sec_of(entry)
        if sec is None:
            raise Fail("D4", "entry RVA 0x%x is not mapped by any section" % entry)
        if not (sec["ch"] & IMAGE_SCN_MEM_EXECUTE):
            raise Fail("D4", "entry RVA 0x%x is inside %s, which is not executable (ch=0x%x)"
                       % (entry, sec["name"], sec["ch"]))
        if not (sec["ch"] & IMAGE_SCN_CNT_CODE):
            raise Fail("D4", "entry RVA 0x%x is inside %s, which is not marked IMAGE_SCN_CNT_CODE"
                       % (entry, sec["name"]))
        off = pe.rva2off(entry, raw_only=True)
        if off is None:
            raise Fail("D4", "entry RVA 0x%x is beyond %s raw data" % (entry, sec["name"]))
        code = bytes(pe.d[off:off + 16])
        if len(code) < 8:
            raise Fail("D4", "entry RVA 0x%x has only %d bytes of code" % (entry, len(code)))
        if code[0] in (0xCC, 0x00, 0x90):
            raise Fail("D4", "entry RVA 0x%x points at padding (first byte 0x%02x)" % (entry, code[0]))
        if code[0] == 0xE9:
            # jmp rel32 thunk：跟过去看目标（最多 3 跳）
            disp = struct.unpack_from("<i", code, 1)[0]
            entry = entry + 5 + disp
            hops += 1
            if hops > 3:
                raise Fail("D4", "entry is a jmp chain longer than 3 hops")
            continue
        break
    for pat, label in PROLOGUES.items():
        if code.startswith(pat):
            return "entry=0x%x (after %d jmp thunk(s)) starts with %s (%s)" % (
                pe.entry, hops, pat.hex(), label)
    raise Fail("D4", "entry RVA 0x%x does not start with a known function prologue (bytes %s)"
               % (entry, code[:8].hex()))


CHECKS = (("D1", check_d1), ("D2", check_d2), ("D3", check_d3), ("D4", check_d4))


def validate(path):
    """跑全部断言；返回 (通过的 [(id, detail)], 失败的 [(id, msg)])。"""
    oks, fails = [], []
    try:
        pe = PE(path)
    except Fail as f:
        return oks, [(f.id, f.msg)]
    for id_, fn in CHECKS:
        try:
            oks.append((id_, fn(pe)))
        except Fail as f:
            fails.append((f.id, f.msg))
    return oks, fails


def iat_calls(path, dll, sym):
    """数「这个符号在 .text 里被取址/调用的点」。

    MinGW/lld 对非 dllimport 的 extern 会发一个本地 thunk（`jmp qword ptr [rip+slot]`，
    `ff 25 disp32`），调用点再 `call rel32` 到 thunk。所以只数 `ff 15`（直接
    `call [rip+slot]`）会得到 0 —— 必须在 thunk 上再跟一跳。
    """
    pe = PE(path)
    slot = pe.iat_slot_rva(dll, sym)
    if slot is None:
        raise SystemExit("iat-calls: %s!%s is not imported by %s" % (dll, sym, path))
    txt = pe.sec(".text")
    if txt is None:
        raise SystemExit("iat-calls: no .text section")
    base = txt["va"]
    code = bytes(pe.d[txt["ra"]:txt["ra"] + txt["rsz"]])

    def target_at(i, insn_len):
        return base + i + insn_len + struct.unpack_from("<i", code, i + insn_len - 4)[0]

    thunks = set()
    direct = 0
    for i in range(len(code) - 8):
        # ff 25 disp32 = jmp qword ptr [rip+slot]  → 本地 thunk
        if code[i] == 0xFF and code[i + 1] == 0x25 and target_at(i, 6) == slot:
            thunks.add(base + i)
        # ff 15 disp32 = call qword ptr [rip+slot] → 直接经 IAT 调用
        elif code[i] == 0xFF and code[i + 1] == 0x15 and target_at(i, 6) == slot:
            direct += 1
        # 48 8b 05 / 48 8b 0d ... = mov reg,[rip+slot]（间接调用前的取址）
        elif code[i] == 0x48 and code[i + 1] == 0x8B and (code[i + 2] & 0xC7) == 0x05 \
                and target_at(i, 7) == slot:
            direct += 1
    calls = 0
    for i in range(len(code) - 5):
        if code[i] == 0xE8:
            t = base + i + 5 + struct.unpack_from("<i", code, i + 1)[0]
            if t in thunks or t == slot:
                calls += 1
    total = calls + direct
    print("calls=%d direct=%d thunks=%d total=%d slot=0x%x rvas=%s" % (
        calls, direct, len(thunks), total, slot,
        ",".join("0x%x" % r for r in sorted(thunks)) or "-"))
    return total


# ---------------------------------------------------------------------------
# --selftest：在临时副本上篡改字节，断言对应断言真的会挂
# ---------------------------------------------------------------------------
def selftest(path):
    oks, fails = validate(path)
    if fails:
        print("selftest: baseline FAILED: " + "; ".join("%s %s" % f for f in fails))
        return 1
    print("selftest: baseline ok (%s)" % ", ".join(i for i, _ in oks))
    pe = PE(path)
    rd = pe.sec(".rdata") or pe.secs[0]
    descs = pe.descriptors()
    if not descs:
        print("selftest: baseline has no imports, cannot mutate")
        return 1
    first = descs[0]
    iat_off = pe.rva2off(first["iat"])
    cases = [
        # (名字, 期望被抓到的断言, 篡改函数(data, pe))
        ("import-dir-rva-into-.text", "D1",
         lambda d, p: struct.pack_into("<I", d, p.dd + 8, p.sec(".text")["va"])),
        ("iat-slot-dangling-rva", "D2",
         lambda d, p: struct.pack_into("<Q", d, iat_off, 0x7EADBEE0)),
        ("sizeofimage-too-small", "D3",
         lambda d, p: struct.pack_into("<I", d, p.oh + 56, 0x1000)),
        ("entry-rva-into-.rdata", "D4",
         lambda d, p: struct.pack_into("<I", d, p.oh + 16, rd["va"])),
        ("entry-rva-at-text-padding", "D4",
         lambda d, p: struct.pack_into("<I", d, p.oh + 16,
                                       p.sec(".text")["va"] + p.sec(".text")["rsz"] - 16)),
    ]
    tmp = tempfile.mkdtemp(prefix="z-pe-deep.")
    bad = 0
    try:
        for name, expect, mutate in cases:
            copy = os.path.join(tmp, name + ".exe")
            shutil.copyfile(path, copy)
            d = bytearray(open(copy, "rb").read())
            mutate(d, pe)
            open(copy, "wb").write(d)
            _o, f = validate(copy)
            ids = [i for i, _ in f]
            if expect not in ids:
                print("selftest: FAIL %s — expected %s, got %s" % (name, expect, ids or "no failure"))
                bad += 1
            else:
                print("selftest: %-26s caught by %s%s" % (
                    name, expect, "" if ids == [expect] else " (also: %s)" % ", ".join(
                        i for i in ids if i != expect)))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    if bad:
        print("selftest: %d/%d mutations NOT caught" % (bad, len(cases)))
        return 1
    print("selftest: %d/%d mutations rejected by the expected assertion (temp copies only)" % (
        len(cases), len(cases)))
    return 0


def main(argv):
    if len(argv) < 2:
        print(__doc__.strip().splitlines()[0], file=sys.stderr)
        print("usage: pe_deep.py <exe> | --iat-calls <exe> <dll> <sym> | --selftest <exe>",
              file=sys.stderr)
        return 2
    if argv[1] == "--iat-calls":
        if len(argv) != 5:
            print("usage: pe_deep.py --iat-calls <exe> <dll> <sym>", file=sys.stderr)
            return 2
        iat_calls(argv[2], argv[3], argv[4])
        return 0
    if argv[1] == "--selftest":
        if len(argv) != 3:
            print("usage: pe_deep.py --selftest <exe>", file=sys.stderr)
            return 2
        return selftest(argv[2])
    oks, fails = validate(argv[1])
    for id_, msg in fails:
        print("FAIL %s: %s" % (id_, msg), file=sys.stderr)
    if fails:
        return 1
    print("PE-DEEP ok: " + " | ".join("%s %s" % (i, m) for i, m in oks))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
