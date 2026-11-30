#!/usr/bin/env python3
"""print_f_seq.py —— `@print_f`（`io.print_float`）**定点小数段**发射序列的构建脚本。

这份脚本是 `std/selfexpr.z` 里 `fe_emit_print_f` 的**可审计模型**：它逐字节生成同一段
机器码，并自带反汇编/自检/真机验证开关。`std/selfexpr.z` 是它的**转写**；两者的一致性
由 `--check-binary <elf>` 校验（在 `--cc=self` 产物里找这串字节，必须逐字节相同）。

参考语义（`snprintf("%g")` 的子集，`|v| ∈ [0, 1e6)`）：纯整数实现，见
`docs/print_f_reference.z`（本脚本与它一一对应）：

    ip = trunc(|v|);  frac = |v| - ip
    nd = digits(ip)                   (ip==0 时 nd = -zz，zz = frac 的前导零个数)
    p    = ip==0 ? 6+zz : max(0, 6-nd)
    scale= 10^p
    xf   = frac*scale;  d = RNE(xf)   (cvtsd2si = 银行家舍入，MXCSR 默认)
    p==0 的平局修正：d==0 且 xf==0.5 且 ip 为奇数 → ip++（进位路径）
    d>=scale → ip++, d=0；ip>=1e6 → ud2
    打印 ip；d!=0 → '.' + (d 去尾零) 两侧补零到 p-tz 位

**ud2 门禁（5 条，"响亮失败"）**：NaN（jp）、+inf/溢出（cvttsd2si→INT64_MIN 的 js）、
|v|>=1e6（jge 1000000）、ip==0 且 zz>=4（|v|<1e-4 ⇒ %g 走指数形式）、进位后 ip>=1e6。

寄存器纪律：只碰 rax rcx rdx r9 r10 r11 + xmm0–xmm4。**绝不碰** rbx / r12–r15 / rsi /
rdi / rbp（callee-saved 或调用方约定）。

栈：`sub rsp,0x30` … `add rsp,0x30`（48 = 16×3，保持 16 字节对齐），槽位：

    [rsp+0x00] IP    截断后的整数部分（非负）
    [rsp+0x08] D     舍入后的数字段；0 = 无小数段；去尾零后改成 d2
    [rsp+0x10] SC    scale = 10^p
    [rsp+0x18] P/L   scratch：先是 p，去尾零时递减成 n=p-tz，再改成前导零个数 L
    [rsp+0x20] SIGN  0/1（负号）
    [rsp+0x28] FRAC  **原始**小数部分（zz 循环会改 xmm0，必须落栈）

承重墙（省了就出静默错值）：
  ① `[rsp+0x28]` 存**原始 frac** —— zz 循环用 `mulsd` 改的是 xmm0 本体（参考实现里 `fv`
     是副本，asm 里只有同一个物理寄存器）；省了它 `0.001` 会打印成 `0.1`。
  ② 每个 `div` 前 `xor edx,edx`，且是**无符号** `div`（不是 `idiv`）。
  ③ 跨 `fe_io_write_*` 的状态**必须落栈**（那些发射器毁掉所有 caller-saved 寄存器）。

用法：
    python3 tools/print_f_seq.py --listing          # 逐指令表（偏移/字节/汇编）
    python3 tools/print_f_seq.py --bin /tmp/x.bin   # 写出整段（含 write 块）
    python3 tools/print_f_seq.py --objdump          # 用 objdump 反汇编核对
    python3 tools/print_f_seq.py --check-binary B   # 在 ELF 里找这串字节（自举产物核对）
    python3 tools/print_f_seq.py --harness /tmp/h.s # 生成真机验证用 .s（.incbin 本序列）
"""

import os
import struct
import subprocess
import sys

# --- 与 std/selfexpr.z 一致的常量（改一处必须改两处） -------------------------
FE_FRAME = 24576  # 栈帧字节数（write_int 的十进制缓冲区在 rbp-(FE_FRAME-64)）

# `fe_io_write_dec` 的 ELF 路径里十进制缓冲区端点：lea r8,[rbp-(FE_FRAME-64)]
DEC_BUF_DISP = 4294967296 - (FE_FRAME - 64)

# 五个"编号的"回填点之外的跳转目标名，方便阅读
BAD = "BAD"          # ud2（响亮失败）
DONE = "DONE"        # 序列出口


class Asm:
    """极简 x86-64 发射器：只提供这段序列用到的那几条指令。"""

    def __init__(self):
        self.b = bytearray()
        self.labels = {}
        self.patches = []  # (disp_off, target_label, kind)
        self.notes = []    # (offset, mnemonic) 供 --listing
        self.uid = 0       # 让同名块（write_int 会发射两次）的局部标签互不冲突

    # -- 基础设施 --
    def uniq(self, name):
        self.uid += 1
        return "%s.%d" % (name, self.uid)

    def note(self, text):
        self.notes.append((len(self.b), text))

    def label(self, name):
        assert name not in self.labels, name
        self.labels[name] = len(self.b)
        self.notes.append((len(self.b), name + ":"))

    def raw(self, *bs):
        for x in bs:
            assert 0 <= x <= 255
            self.b.append(x)

    def imm32(self, v):
        for x in struct.pack("<I", v & 0xFFFFFFFF):
            self.b.append(x)

    def imm64(self, v):
        for x in struct.pack("<Q", v & 0xFFFFFFFFFFFFFFFF):
            self.b.append(x)

    def rel32(self, target):
        """记一个 rel32 回填点；解析发生在整段布局确定之后。"""
        off = len(self.b)
        self.imm32(0)
        self.patches.append((off, target))

    # -- 指令（每条都注明机器码） --
    def sub_rsp_30(self):
        self.note("sub rsp,0x30")
        self.raw(0x48, 0x83, 0xEC, 0x30)

    def add_rsp_30(self):
        self.note("add rsp,0x30")
        self.raw(0x48, 0x83, 0xC4, 0x30)

    def mov_q_rsp_i32(self, disp, v):
        """mov qword [rsp+disp8], imm32 —— 48 C7 44 24 dd imm32"""
        self.note("mov qword [rsp+0x%02x],%d" % (disp, v))
        self.raw(0x48, 0xC7, 0x44, 0x24, disp)
        self.imm32(v)

    def mov_b_rsp_i8(self, disp, v):
        """mov byte [rsp+disp8], imm8 —— C6 44 24 dd ib"""
        self.note("mov byte [rsp+0x%02x],%d" % (disp, v))
        self.raw(0xC6, 0x44, 0x24, disp, v)

    def mov_rsp_q_r(self, reg, disp):
        """mov qword [rsp+disp8], r64（reg = 0: rax / 1: rcx）"""
        self.note("mov [rsp+0x%02x],%s" % (disp, ("rax", "rcx")[reg]))
        if reg == 0:
            self.raw(0x48, 0x89, 0x44, 0x24, disp)
        elif reg == 1:
            self.raw(0x48, 0x89, 0x4C, 0x24, disp)
        else:
            raise AssertionError(reg)

    def mov_rsp_q_r9(self, disp):
        """4C 89 4C 24 dd —— mov [rsp+disp8], r9"""
        self.note("mov [rsp+0x%02x],r9" % disp)
        self.raw(0x4C, 0x89, 0x4C, 0x24, disp)

    def mov_r_q_rsp(self, reg, disp):
        """mov r64, [rsp+disp8]（rax / rcx）"""
        self.note("mov %s,[rsp+0x%02x]" % (("rax", "rcx")[reg], disp))
        if reg == 0:
            self.raw(0x48, 0x8B, 0x44, 0x24, disp)
        elif reg == 1:
            self.raw(0x48, 0x8B, 0x4C, 0x24, disp)
        else:
            raise AssertionError(reg)

    def movq_xmm_rax(self, xmm):
        """66 48 0F 6E /r —— movq xmm, rax"""
        self.note("movq xmm%d,rax" % xmm)
        self.raw(0x66, 0x48, 0x0F, 0x6E, 0xC0 | (xmm << 3))

    def movq_xmm_r11(self, xmm):
        """66 49 0F 6E /r —— movq xmm, r11"""
        self.note("movq xmm%d,r11" % xmm)
        self.raw(0x66, 0x49, 0x0F, 0x6E, 0xC3 | (xmm << 3))

    def mov_r11_i64(self, v):
        self.note("mov r11,0x%016x" % v)
        self.raw(0x49, 0xBB)
        self.imm64(v)

    def bt_rax_63(self):
        self.note("bt rax,63")
        self.raw(0x48, 0x0F, 0xBA, 0xE0, 0x3F)

    def btr_rax_63(self):
        self.note("btr rax,63")
        self.raw(0x48, 0x0F, 0xBA, 0xF0, 0x3F)

    def cvttsd2si_rax_xmm0(self):
        self.note("cvttsd2si rax,xmm0   ; 截断")
        self.raw(0xF2, 0x48, 0x0F, 0x2C, 0xC0)

    def cvtsd2si_rax_xmm0(self):
        self.note("cvtsd2si rax,xmm0   ; RNE = 银行家舍入")
        self.raw(0xF2, 0x48, 0x0F, 0x2D, 0xC0)

    def cvtsi2sd_xmm_rax(self, xmm):
        self.note("cvtsi2sd xmm%d,rax" % xmm)
        self.raw(0xF2, 0x48, 0x0F, 0x2A, 0xC0 | (xmm << 3))

    def cvtsi2sd_xmm_r9(self, xmm):
        self.note("cvtsi2sd xmm%d,r9" % xmm)
        self.raw(0xF2, 0x49, 0x0F, 0x2A, 0xC1 | (xmm << 3))

    def cvtsi2sd_xmm_r10(self, xmm):
        self.note("cvtsi2sd xmm%d,r10" % xmm)
        self.raw(0xF2, 0x49, 0x0F, 0x2A, 0xC2 | (xmm << 3))

    def subsd(self, dst, src):
        self.note("subsd xmm%d,xmm%d" % (dst, src))
        self.raw(0xF2, 0x0F, 0x5C, 0xC0 | (dst << 3) | src)

    def mulsd(self, dst, src):
        self.note("mulsd xmm%d,xmm%d" % (dst, src))
        self.raw(0xF2, 0x0F, 0x59, 0xC0 | (dst << 3) | src)

    def xorps(self, dst, src):
        self.note("xorps xmm%d,xmm%d" % (dst, src))
        self.raw(0x0F, 0x57, 0xC0 | (dst << 3) | src)

    def ucomisd(self, a, b):
        self.note("ucomisd xmm%d,xmm%d" % (a, b))
        self.raw(0x66, 0x0F, 0x2E, 0xC0 | (a << 3) | b)

    def movsd_rsp_xmm(self, disp, xmm):
        self.note("movsd [rsp+0x%02x],xmm%d" % (disp, xmm))
        self.raw(0xF2, 0x0F, 0x11, 0x44, 0x24, disp)

    def movsd_xmm_rsp(self, xmm, disp):
        self.note("movsd xmm%d,[rsp+0x%02x]" % (xmm, disp))
        self.raw(0xF2, 0x0F, 0x10, 0x40 | (xmm << 3) | 0x04, 0x24, disp)

    def cmp_rax_i32(self, v):
        self.note("cmp rax,%d" % v)
        self.raw(0x48, 0x3D)
        self.imm32(v)

    def cmp_rax_i8(self, v):
        self.note("cmp rax,%d" % v)
        self.raw(0x48, 0x83, 0xF8, v)

    def cmp_ecx_i8(self, v):
        self.note("cmp ecx,%d" % v)
        self.raw(0x83, 0xF9, v)

    def cmp_q_rsp_i8(self, disp, v):
        """cmp qword [rsp+disp8], imm8 —— 48 83 7C 24 dd ib"""
        self.note("cmp qword [rsp+0x%02x],%d" % (disp, v))
        self.raw(0x48, 0x83, 0x7C, 0x24, disp, v)

    def cmp_q_rsp_i32(self, disp, v):
        """cmp qword [rsp+disp8], imm32 —— 48 81 7C 24 dd imm32"""
        self.note("cmp qword [rsp+0x%02x],%d" % (disp, v))
        self.raw(0x48, 0x81, 0x7C, 0x24, disp)
        self.imm32(v)

    def cmp_rax_rsp(self, disp):
        """cmp rax,[rsp+disp8] —— 48 3B 44 24 dd"""
        self.note("cmp rax,[rsp+0x%02x]" % disp)
        self.raw(0x48, 0x3B, 0x44, 0x24, disp)

    def cmp_b_rsp_i8(self, disp, v):
        """cmp byte [rsp+disp8], imm8 —— 80 7C 24 dd ib"""
        self.note("cmp byte [rsp+0x%02x],%d" % (disp, v))
        self.raw(0x80, 0x7C, 0x24, disp, v)

    def test_r_r(self, a, b):
        """test r64,r64（rax/rcx/rdx）"""
        name = {0: "rax", 1: "rcx", 2: "rdx"}[a]
        self.note("test %s,%s" % (name, {0: "rax", 1: "rcx", 2: "rdx"}[b]))
        self.raw(0x48, 0x85, 0xC0 | (a << 3) | b)

    def test_cl_1(self):
        self.note("test cl,1")
        self.raw(0xF6, 0xC1, 0x01)

    def div_r10(self):
        self.note("div r10             ; 无符号！rdx 必须已清零")
        self.raw(0x49, 0xF7, 0xF2)

    def imul_r9_r10(self):
        self.note("imul r9,r10")
        self.raw(0x4D, 0x0F, 0xAF, 0xCA)

    def xor_edx_edx(self):
        self.note("xor edx,edx")
        self.raw(0x31, 0xD2)

    def xor_ecx_ecx(self):
        self.note("xor ecx,ecx")
        self.raw(0x31, 0xC9)

    def xor_eax_eax(self):
        self.note("xor eax,eax")
        self.raw(0x31, 0xC0)

    def mov_ecx_i32(self, v):
        self.note("mov ecx,%d" % v)
        self.raw(0xB9)
        self.imm32(v)

    def mov_r9d_i32(self, v):
        self.note("mov r9d,%d" % v)
        self.raw(0x41, 0xB9)
        self.imm32(v)

    def mov_r10d_i32(self, v):
        self.note("mov r10d,%d" % v)
        self.raw(0x41, 0xBA)
        self.imm32(v)

    def mov_al_i8(self, v):
        self.note("mov al,0x%02x" % v)
        self.raw(0xB0, v)

    def inc_ecx(self):
        self.note("inc ecx             ; zz++")
        self.raw(0xFF, 0xC1)

    def inc_r9d(self):
        self.note("inc r9d")
        self.raw(0x41, 0xFF, 0xC1)

    def inc_r9(self):
        self.note("inc r9")
        self.raw(0x49, 0xFF, 0xC1)

    def dec_rcx(self):
        self.note("dec rcx")
        self.raw(0x48, 0xFF, 0xC9)

    def neg_r9(self):
        self.note("neg r9")
        self.raw(0x49, 0xF7, 0xD9)

    def mov_r9_rcx(self):
        self.note("mov r9,rcx          ; r9 = zz")
        self.raw(0x49, 0x89, 0xC9)

    def mov_rcx_rax(self):
        self.note("mov rcx,rax")
        self.raw(0x48, 0x89, 0xC1)

    def mov_rax_rcx(self):
        self.note("mov rax,rcx          ; rax = d2")
        self.raw(0x48, 0x89, 0xC8)

    def sub_rcx_r9(self):
        self.note("sub rcx,r9")
        self.raw(0x4C, 0x29, 0xC9)

    def cmovs_rcx_rax(self):
        self.note("cmovs rcx,rax       ; p<0 → 0")
        self.raw(0x48, 0x0F, 0x48, 0xC8)

    def inc_q_rsp(self, disp):
        self.note("inc qword [rsp+0x%02x]" % disp)
        self.raw(0x48, 0xFF, 0x44, 0x24, disp)

    def dec_q_rsp(self, disp):
        self.note("dec qword [rsp+0x%02x]" % disp)
        self.raw(0x48, 0xFF, 0x4C, 0x24, disp)

    def jcc(self, op, target):
        """Jcc rel32（op = 0x8? 的低字节）"""
        self.note("j%s %s" % (CC_NAME[op], target))
        self.raw(0x0F, op)
        self.rel32(target)

    def jmp(self, target):
        self.note("jmp %s" % target)
        self.raw(0xE9)
        self.rel32(target)

    def ud2(self):
        self.note("ud2                 ; 响亮失败")
        self.raw(0x0F, 0x0B)

    # -- 五个 `fe_io_write_*` 块（与 std/selfexpr.z 的同名发射器逐字节一致，ELF 路径） --
    def write_char(self):
        """fe_io_write_char 的 ELF 路径：31 字节（al = 要写的字节）。"""
        self.note("==> fe_io_write_char (31B, ELF)")
        self.raw(0x48, 0x83, 0xEC, 16)                        # sub rsp,16
        self.raw(0x88, 0x04, 0x24)                            # mov [rsp],al
        self.raw(0x48, 0x89, 0xE6)                            # mov rsi,rsp
        self.raw(0xBA); self.imm32(1)                         # mov edx,1
        self.raw(0xBF); self.imm32(1)                         # mov edi,1
        self.raw(0xB8); self.imm32(1)                         # mov eax,1
        self.raw(0x0F, 0x05)                                  # syscall
        self.raw(0x48, 0x83, 0xC4, 16)                        # add rsp,16

    def write_int_signed(self):
        """fe_io_write_int → fe_io_write_dec(sgn=true) 的 ELF 路径（rax = 有符号 i64）。"""
        self.note("==> fe_io_write_int (96B, ELF)")
        l1, wl, l2 = self.uniq("WI_L1"), self.uniq("WI_LOOP"), self.uniq("WI_L2")
        self.raw(0x45, 0x31, 0xC9)                            # xor r9d,r9d
        self.raw(0x48, 0x85, 0xC0)                            # test rax,rax
        self.raw(0x0F, 0x89); self.rel32(l1)             # jns L1
        self.raw(0x48, 0xF7, 0xD8)                            # neg rax
        self.raw(0x41, 0xB9); self.imm32(1)                   # mov r9d,1
        self.label(l1)
        self.raw(0x31, 0xC9)                                  # xor ecx,ecx
        self.raw(0x4C, 0x8D, 0x85); self.imm32(DEC_BUF_DISP)  # lea r8,[rbp-(FE_FRAME-64)]
        self.raw(0x41, 0xBA); self.imm32(10)                  # mov r10d,10
        self.label(wl)
        self.raw(0x31, 0xD2)                                  # xor edx,edx
        self.raw(0x49, 0xF7, 0xF2)                            # div r10
        self.raw(0x80, 0xC2, 48)                              # add dl,48
        self.raw(0x49, 0xFF, 0xC8)                            # dec r8
        self.raw(0x41, 0x88, 0x10)                            # mov [r8],dl
        self.raw(0xFF, 0xC1)                                  # inc ecx
        self.raw(0x48, 0x85, 0xC0)                            # test rax,rax
        self.raw(0x0F, 0x85); self.rel32(wl)           # jnz WI_LOOP
        self.raw(0x45, 0x85, 0xC9)                            # test r9d,r9d
        self.raw(0x0F, 0x84); self.rel32(l2)             # jz L2
        self.raw(0x49, 0xFF, 0xC8)                            # dec r8
        self.raw(0x41, 0xC6, 0x00, 45)                        # mov byte [r8],'-'
        self.raw(0xFF, 0xC1)                                  # inc ecx
        self.label(l2)
        self.raw(0x89, 0xCA)                                  # mov edx,ecx
        self.raw(0x4C, 0x89, 0xC6)                            # mov rsi,r8
        self.raw(0xBF); self.imm32(1)                         # mov edi,1
        self.raw(0xB8); self.imm32(1)                         # mov eax,1
        self.raw(0x0F, 0x05)                                  # syscall


CC_NAME = {
    0x82: "b", 0x83: "ae", 0x84: "z", 0x85: "ne", 0x86: "be",
    0x88: "s", 0x8C: "l", 0x8D: "ge", 0x8A: "p",
}


def build():
    """发射整段序列（含内联的 3×write_char + 2×write_int），回填全部 rel32。"""
    a = Asm()
    S_IP, S_D, S_SC, S_PL, S_SIGN, S_FRAC = 0x00, 0x08, 0x10, 0x18, 0x20, 0x28
    # ---------------------------------------------------------------- 序言
    a.sub_rsp_30()
    a.mov_b_rsp_i8(S_SIGN, 0)               # SIGN = 0
    a.movq_xmm_rax(0)                       # xmm0 = v（rax 里是 f64 位模式）
    a.ucomisd(0, 0)                         # NaN？
    a.jcc(0x8A, BAD)                        # jp BAD   —— 门禁 1：NaN
    a.bt_rax_63()                           # CF = 符号位
    a.jcc(0x83, "POS")                      # jnc POS
    a.mov_b_rsp_i8(S_SIGN, 1)               # SIGN = 1（-0.0 也算负：%g 打 "-0"）
    a.btr_rax_63()                          # rax = |v| 的位模式
    a.movq_xmm_rax(0)                       # xmm0 = |v|
    a.label("POS")
    # ------------------------------------------------- ip = trunc(|v|) + 值域门禁
    a.cvttsd2si_rax_xmm0()                  # rax = trunc(|v|)
    # **`cvttsd2si` 不设标志位**：`js` 之前必须显式 `test rax,rax`（否则读的是别处的 SF，
    # +inf 会一路走到打印 `-9223372036854775808`）。
    a.test_r_r(0, 0)
    a.jcc(0x88, BAD)                        # js BAD   —— 门禁 2：+inf / 溢出 → INT64_MIN
    a.cmp_rax_i32(1000000)
    a.jcc(0x8D, BAD)                        # jge BAD  —— 门禁 3：|v| >= 1e6
    a.mov_rsp_q_r(0, S_IP)                  # IP = rax
    a.cvtsi2sd_xmm_rax(1)                   # xmm1 = (double)ip
    a.subsd(0, 1)                           # xmm0 = frac
    a.movsd_rsp_xmm(S_FRAC, 0)              # FRAC = frac（原始值，承重墙 ①）
    # ------------------------------------------------- nd = 整数位数
    a.mov_r9d_i32(1)                        # r9d = nd = 1
    a.mov_r10d_i32(10)                      # r10 = 10（后面所有 div 的除数）
    a.label("NDL")
    a.cmp_rax_i8(10)
    a.jcc(0x82, "NDD")                      # jb NDD
    a.xor_edx_edx()                         # 承重墙 ②：div 前清 rdx
    a.div_r10()                             # 无符号 div
    a.inc_r9d()
    a.jmp("NDL")
    a.label("NDD")
    a.cmp_q_rsp_i8(S_IP, 0)
    a.jcc(0x85, "NDJ")                      # jne NDJ（ip != 0 → 已有整数位）
    # ------------------------------------------------- ip == 0：zz = 前导零个数
    a.cvtsi2sd_xmm_r10(1)                   # xmm1 = 10.0
    a.xorps(3, 3)                           # xmm3 = 0.0
    a.mov_r11_i64(0x3FB999999999999A)       # 0.1 的 IEEE 位模式
    a.movq_xmm_r11(4)                       # xmm4 = 0.1
    a.xor_ecx_ecx()                         # zz = 0
    a.label("ZZL")
    a.ucomisd(0, 4)                         # fv 与 0.1 比
    a.jcc(0x83, "ZZD")                      # jae ZZD（fv >= 0.1 → 停）
    a.ucomisd(0, 3)                         # fv 与 0.0 比
    a.jcc(0x86, "ZZD")                      # jbe ZZD（fv <= 0 → 停）
    a.cmp_ecx_i8(7)
    a.jcc(0x83, "ZZD")                      # jae ZZD（zz >= 7 → 停，防御性）
    a.mulsd(0, 1)                           # fv *= 10（改的是 xmm0 本体！）
    a.inc_ecx()
    a.jmp("ZZL")
    a.label("ZZD")
    a.cmp_ecx_i8(4)
    a.jcc(0x8D, BAD)                        # jge BAD  —— 门禁 4：|v| < 1e-4（指数形式）
    a.mov_r9_rcx()                          # r9 = zz
    a.neg_r9()                              # r9 = -zz = nd
    a.label("NDJ")
    # ------------------------------------------------- p = max(0, 6 - nd)
    a.mov_ecx_i32(6)
    a.xor_eax_eax()                         # （先清 eax：sub 之后还要用它的标志）
    a.sub_rcx_r9()                          # rcx = 6 - nd
    a.cmovs_rcx_rax()                       # p = max(0, p)
    a.mov_rsp_q_r(1, S_PL)                  # P = p（scratch 槽）
    # ------------------------------------------------- scale = 10^p
    a.mov_r9d_i32(1)
    a.label("SCL")
    a.test_r_r(1, 1)
    a.jcc(0x84, "SCD")                      # jz SCD
    a.imul_r9_r10()
    a.dec_rcx()
    a.jmp("SCL")
    a.label("SCD")
    a.mov_rsp_q_r9(S_SC)                    # SC = scale
    # ------------------------------------------------- xf = frac*scale；d = RNE(xf)
    a.movsd_xmm_rsp(0, S_FRAC)              # 重新读回**原始** frac（承重墙 ①）
    a.cvtsi2sd_xmm_r9(1)                    # xmm1 = (double)scale
    a.mulsd(0, 1)                           # xf
    a.cvtsd2si_rax_xmm0()                   # d = RNE(xf)
    a.mov_rsp_q_r(0, S_D)                   # D = d
    # ------------------------------- p==0 平局修正（参考算法的 bug：要看 ip 末位奇偶）
    a.test_r_r(0, 0)
    a.jcc(0x85, "FIXD")                     # jnz FIXD（d != 0 → 不是平局）
    a.mov_r11_i64(0x3FE0000000000000)       # 0.5
    a.movq_xmm_r11(2)                       # xmm2 = 0.5
    a.ucomisd(0, 2)
    a.jcc(0x85, "FIXD")                     # jne FIXD（xf != 0.5 → 不是平局）
    a.mov_r_q_rsp(1, S_IP)
    a.test_cl_1()
    a.jcc(0x84, "FIXD")                     # jz FIXD（ip 偶 → 保持不动）
    a.jmp("CARRY")                          # ip 奇 + 平局 → 进位（复用进位路径的 1e6 门禁）
    a.label("FIXD")
    a.cmp_rax_rsp(S_SC)                     # d 与 scale 比
    a.jcc(0x8C, "NOCARRY")                  # jl NOCARRY
    a.label("CARRY")
    a.inc_q_rsp(S_IP)                       # ip++
    a.mov_q_rsp_i32(S_D, 0)                 # d = 0
    a.cmp_q_rsp_i32(S_IP, 1000000)
    a.jcc(0x8D, BAD)                        # jge BAD  —— 门禁 5：进位后 ip >= 1e6
    a.label("NOCARRY")
    # ------------------------------------------------- 小数段预处理
    a.mov_r_q_rsp(0, S_D)
    a.test_r_r(0, 0)
    a.jcc(0x84, "PRIP0")                    # jz PRIP0（无小数段）
    # 去尾零：d2 = d / 10^tz，同时 P 槽递减成 n = p - tz
    a.label("STL")
    a.mov_rcx_rax()                         # 保留除之前的值
    a.xor_edx_edx()
    a.div_r10()
    a.test_r_r(2, 2)                        # rdx = 余数
    a.jcc(0x85, "STD")                      # jnz STD（余数非 0 → 除尽）
    a.dec_q_rsp(S_PL)
    a.jmp("STL")
    a.label("STD")
    a.mov_rsp_q_r(1, S_D)                   # D = d2（去尾零后的值）
    a.mov_rax_rcx()                         # A = digits(d2)
    a.mov_r9d_i32(1)
    a.label("DGL")
    a.xor_edx_edx()
    a.div_r10()
    a.test_r_r(0, 0)
    a.jcc(0x84, "DGD")                      # jz DGD
    a.inc_r9()
    a.jmp("DGL")
    a.label("DGD")
    # L = n - A（前导零个数）= P 槽 − A
    a.mov_r_q_rsp(1, S_PL)
    a.sub_rcx_r9()
    a.mov_rsp_q_r(1, S_PL)                  # P 槽复用为前导零计数器
    # ------------------------------------------------- 打印
    a.label("PRIP0")
    a.cmp_b_rsp_i8(S_SIGN, 0)
    a.jcc(0x84, "PRIP")                     # jz PRIP
    a.mov_al_i8(0x2D)                       # '-'
    a.write_char()
    a.label("PRIP")
    a.mov_r_q_rsp(0, S_IP)
    a.write_int_signed()                    # 整数部分（ip 非负）
    a.mov_r_q_rsp(0, S_D)                   # d2（无小数段时是 0）
    a.test_r_r(0, 0)
    a.jcc(0x84, DONE)                       # jz DONE
    a.mov_al_i8(0x2E)                       # '.'
    a.write_char()
    a.label("ZLL")
    a.mov_r_q_rsp(1, S_PL)
    a.test_r_r(1, 1)
    a.jcc(0x84, "ZLD")                      # jz ZLD
    a.dec_q_rsp(S_PL)
    a.mov_al_i8(0x30)                       # '0'
    a.write_char()
    a.jmp("ZLL")
    a.label("ZLD")
    a.mov_r_q_rsp(0, S_D)
    a.write_int_signed()                    # 小数段（去尾零后的 d2，前面补过零）
    a.label(DONE)
    a.add_rsp_30()
    a.jmp("OVER")                           # 跳过 ud2 块（ud2 只许被跳转到达）
    a.label(BAD)
    a.ud2()                                 # 门禁：响亮失败（SIGILL / rc=132）
    a.label("OVER")
    return a


def assemble(a):
    """回填 rel32：所有跳转都在本段内部 ⇒ 整段位置无关。"""
    b = bytearray(a.b)
    for off, target in a.patches:
        if target not in a.labels:
            raise SystemExit("unresolved label: %s" % target)
        rel = a.labels[target] - (off + 4)
        struct.pack_into("<i", b, off, rel)
    return bytes(b)


def sizes():
    """自有指令序列 / 各 write 块 的字节数（供报告与 docstring 核对）。"""
    one_char = Asm(); one_char.write_char()
    one_int = Asm(); one_int.write_int_signed()
    assert not one_char.patches
    # write_int 的两个内部跳转在独立发射时也能自洽（同一块内）
    ai = assemble(one_int)
    return len(one_char.b), len(ai)


def listing(a, blob):
    out = []
    for i, (off, text) in enumerate(a.notes):
        end = a.notes[i + 1][0] if i + 1 < len(a.notes) else len(a.b)
        if end == off:
            out.append("%04x  %-44s %s" % (off, "", text))
        else:
            hx = " ".join("%02x" % x for x in blob[off:end])
            out.append("%04x  %-44s %s" % (off, hx, text))
    return "\n".join(out)


def main(argv):
    a = build()
    blob = assemble(a)
    ch, wi = sizes()
    own = len(blob) - 3 * ch - 2 * wi
    own_patches = len([p for p in a.patches if p[1] not in
                       ("WI_L1.1", "WI_LOOP.2", "WI_L2.3", "WI_L1.4", "WI_LOOP.5", "WI_L2.6")])
    total_note = ("自有序列 %d B + 3×write_char(%d B) + 2×write_int(%d B) = %d B；"
                  "rel32 回填点：自有 %d 个 / 全段 %d 个（另 %d 个在 fe_io_write_dec 内部）" % (
                      own, ch, wi, len(blob), own_patches, len(a.patches),
                      len(a.patches) - own_patches))
    if not argv or argv[0] in ("-h", "--help"):
        print(__doc__)
        print(total_note)
        return 0
    cmd = argv[0]
    if cmd == "--listing":
        print(listing(a, blob))
        print("# " + total_note)
        return 0
    if cmd == "--bin":
        path = argv[1] if len(argv) > 1 else "/tmp/print_f_seq.bin"
        with open(path, "wb") as f:
            f.write(blob)
        print("%s: %d bytes (%s)" % (path, len(blob), total_note))
        return 0
    if cmd == "--objdump":
        path = "/tmp/print_f_seq.bin"
        with open(path, "wb") as f:
            f.write(blob)
        print("# " + total_note)
        subprocess.run(["objdump", "-D", "-b", "binary", "-m", "i386:x86-64",
                        "-M", "intel", path], check=True)
        return 0
    if cmd == "--check-binary":
        with open(argv[1], "rb") as f:
            data = f.read()
        n = data.count(blob)
        print("check-binary: %s contains the %d-byte sequence %d time(s)" % (argv[1], len(blob), n))
        return 0 if n >= 1 else 1
    if cmd == "--harness-fuzz":
        # 随机语料：|v| 都落在定点范围内（[1e-4, 1e6)），用于大样本对拍
        import random
        n = int(argv[1]) if len(argv) > 1 else 1000
        seed = int(argv[2]) if len(argv) > 2 else 1
        random.seed(seed)
        vs = []
        while len(vs) < n:
            e = random.uniform(-4.0, 6.0)
            v = random.uniform(0.1, 10.0) * (10.0 ** e)
            if random.random() < 0.5:
                v = -v
            a = abs(v)
            if a < 1e-4 or a >= 1e6:
                continue
            vs.append(v)
        path = argv[3] if len(argv) > 3 else "/tmp/pf_fuzz.s"
        make_harness(path, blob, vals=vs)
        print(path)
        return 0
    if cmd == "--harness":
        path = argv[1] if len(argv) > 1 else "/tmp/print_f_harness.s"
        make_harness(path, blob)
        print(path)
        return 0
    raise SystemExit("unknown option: %s" % cmd)


# --- 真机验证：把这段序列单独装进一个 ELF 里跑（本脚本自带的反向证据通道） -------
HARNESS = r"""
# 由 tools/print_f_seq.py --harness 生成：只用来**真机**验证这段发射序列本身。
# 约定与 --cc=self 的帧一致：rbp 是帧顶，[rbp-FE_FRAME, rbp) 是栈帧；
# 我们的序列只用 [rsp+0..0x28]（rsp 会临时下沉 0x30），write_int 用 rbp-(FE_FRAME-64)。
        .text
        .globl _start
_start:
        mov     %rsp, %rbp              # rbp = 帧顶（内核给的栈下面还有很大空间）
        and     $-16, %rsp
        mov     16(%rbp), %rsi          # argv[1]
        xor     %eax, %eax              # 解析十进制 index
1:      movzbl  (%rsi), %ecx
        test    %ecx, %ecx
        jz      2f
        imul    $10, %rax, %rax
        lea     -48(%rcx,%rax), %rax
        inc     %rsi
        jmp     1b
2:      lea     table(%rip), %rdx
        mov     (%rdx,%rax,8), %rax     # rax = 该用例的 f64 位模式
        jmp     blob_start

finish:                                 # 序列跑完后：写一个 '\n' 再退出
        movb    $10, %al
        sub     $16, %rsp
        movb    %al, (%rsp)
        mov     %rsp, %rsi
        mov     $1, %edx
        mov     $1, %edi
        mov     $1, %eax
        syscall
        add     $16, %rsp
        xor     %edi, %edi
        mov     $60, %eax
        syscall

blob_start:
BLOB_BYTES
after_blob:
        jmp     finish

        .data
        .align 8
table:
TABLE_VALUES
"""


def make_harness(path, blob, vals=None, extra=None, bad=None):
    """生成验证用 .s：内联整段序列字节 + 一张 f64 位模式表。"""
    if vals is not None:
        allv = list(vals)
        quads = ["        .quad 0x%016x" % struct.unpack("<Q", struct.pack("<d", v))[0]
                 for v in allv]
        src = HARNESS
        lines = ["\t.byte " + ", ".join("0x%02x" % x for x in blob[i:i + 16])
                 for i in range(0, len(blob), 16)]
        src = src.replace("BLOB_BYTES", "\n".join(lines))
        src = src.replace("TABLE_VALUES", "\n".join(quads))
        with open(path, "w") as f:
            f.write(src)
        with open(path + ".values", "w") as f:
            for v in allv:
                f.write(repr(v) + "\n")
        return
    # 24 个设计验证值 + 边界/进位/ud2 组
    vals = [
        0.5, 0.75, 1.25, 2.5, 3.75, 10.5, 99.99, 1000.125, 0.001, 0.0025, 6.022,
        7.5, 1.0, 65535.0, 0.0625, 12.0625, 500000.5, 1.5, 2.0, 0.1, 0.2, 0.3,
        2.71828, 3.14159,
    ]
    extra = [123456.5, 100001.5, 123457.5, 123459.5, 999999.5, 1.00005, 100.5,
             0.0001, 0.0009, 0.00015, 0.00012345, 0.9999999, 9.999999, 1.000001,
             0.1234567, 123.456, 1234.5678, 99.99999, 999999.0, 0.0, -0.0, -42.0,
             -0.5, -1.25, -123.456, -0.0001, 3.0, 7.0, 21.0, -7.0, -0.0]
    bad = [float("nan"), float("inf"), 1e6, 999999.9, 999999.6, 0.000099, 0.00005,
           float("-inf"), -1e6]
    allv = vals + extra + bad
    quads = []
    for v in allv:
        bits = struct.unpack("<Q", struct.pack("<d", v))[0]
        quads.append("        .quad 0x%016x" % bits)
    # 字节**内联**进 .s（不用 .incbin）：内容一变 .s 就变，编译器缓存不会留旧产物。
    lines = ["\t.byte " + ", ".join("0x%02x" % x for x in blob[i:i + 16])
             for i in range(0, len(blob), 16)]
    src = HARNESS.replace("BLOB_BYTES", "\n".join(lines))
    src = src.replace("TABLE_VALUES", "\n".join(quads))
    with open(path, "w") as f:
        f.write(src)
    with open(path + ".values", "w") as f:
        for v in allv:
            f.write(repr(v) + "\n")


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
