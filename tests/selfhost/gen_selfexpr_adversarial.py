#!/usr/bin/env python3
"""gen_selfexpr_adversarial.py — 生成大量**合法**的 Z 程序，用于 `tools/ccself_diff.sh` 的差分测试。

目的：`z build --cc=self`（Z 写的后端，std/selfexpr.z）与参考实现（`z build`）对**同一合法程序**
必须给出**逐字节相同的 stdout** 与**相同退出码**。这里的生成器只负责"造形状"：
每个程序都很小、都打印自己算出来的每个值（静默错值只要出现就一定会落到 stdout 上），
最后用 `./z check` 过滤出参考实现真正接受的程序（生成器自己也会丢弃被拒的）。

用法：
    python3 tests/selfhost/gen_selfexpr_adversarial.py --out /tmp/gen --check
    python3 tests/selfhost/gen_selfexpr_adversarial.py -n 40 --seed 7 --out /tmp/gen40 --check
    python3 tests/selfhost/gen_selfexpr_adversarial.py --list-families

确定性：同一 `--seed` + 同一 `--n` 产出的程序集合与内容完全一致（文件名带 family 与序号）。
不写仓库里的任何东西（`--out` 指向哪就只写哪），不联网。

族（family）：arith / cast / cmp / shift / divmod / struct / array / forloop / enumpay /
errset / defer / optional / comptime / strings / chars / method / mutparam / heap / mixed
"""

import argparse
import os
import random
import shutil
import subprocess
import sys

# ---------------------------------------------------------------------------- 通用壳

HEAD = "module main;\n\nimport std.io;\n\n"

HELPERS = """fn p(name: str, v: i64) -> void {
    io.print(name);
    io.print_int(v);
    io.newline();
}

fn pu(name: str, v: u64) -> void {
    io.print(name);
    io.print_uint(v);
    io.newline();
}

fn pb(name: str, v: bool) -> void {
    io.print(name);
    io.print_bool(v);
    io.newline();
}

fn pc(name: str, c: char) -> void {
    io.print(name);
    io.print_char(c);
    io.newline();
}
"""

INT_TYPES = ["i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64"]
SIGNED = {"i8", "i16", "i32", "i64"}
WIDTH = {"i8": 8, "i16": 16, "i32": 32, "i64": 64, "u8": 8, "u16": 16, "u32": 32, "u64": 64}

# 每个宽度的代表性取值：0 / 1 / 边界 / 负值（无符号族用"高半区"）
def values_for(t, rng):
    w = WIDTH[t]
    if t in SIGNED:
        lo, hi = -(1 << (w - 1)), (1 << (w - 1)) - 1
    else:
        lo, hi = 0, (1 << w) - 1
    cand = [lo, hi, 0, 1, lo + 1, hi - 1]
    if t in SIGNED:
        cand += [-1, -2, 7, -7, 100, -100]
        if w >= 32:
            cand += [2147483647, -2147483648, 4294967296, -4294967296]
    else:
        cand += [7, 100, 255, 256, 65535, 65536]
        if w >= 32:
            cand += [2147483648, 4294967295, 4294967296]
        if w >= 64:
            cand += [9223372036854775807, 9223372036854775808, 18446744073709551615]
    cand = [v for v in cand if lo <= v <= hi]
    return rng.choice(cand)


def print_int_stmt(label, expr, t):
    """按类型选打印方式：u64 用 print_uint，其余 as i64 后 print_int。"""
    if t == "u64":
        return f'    pu("{label}=" , {expr} as u64);\n'
    return f'    p("{label}=", ({expr}) as i64);\n'


# ---------------------------------------------------------------------------- 各族生成器

SAFE_MAG = {"i8": 11, "i16": 180, "i32": 46340, "i64": 3037000499,
            "u8": 15, "u16": 250, "u32": 65535, "u64": 3037000499}


def in_range(t, v):
    w = WIDTH[t]
    if t in SIGNED:
        return -(1 << (w - 1)) <= v <= (1 << (w - 1)) - 1
    return 0 <= v < (1 << w)


def fam_arith(rng, i):
    """算术：**不越界**的取值范围（参考实现对越界整数算术是 panic，不是错值）。

    越界算术（`i32` 的 `2147483647 + 1`）在参考实现里是 runtime panic（SIGABRT），
    本后端是 64 位精确值 —— 那是"64 位整数模型"的已知边界（见 std/selfexpr.z 文件头），
    不是本族要测的 codegen 缺陷，所以这里所有操作数/结果都留在声明宽度内。
    """
    t = rng.choice(INT_TYPES)
    m = SAFE_MAG[t]
    lo = -m if t in SIGNED else 0
    a = rng.randint(lo, m)
    b = rng.randint(lo, m)
    cands = [("add", a + b, "a + b"), ("sub", a - b, "a - b"), ("mul", a * b, "a * b"),
             ("zero_l", 0 - a, "0 - a"), ("neg", -a, "-a"),
             ("paren", (a + b) * (a - b), "(a + b) * (a - b)"),
             ("mixed", a * 2 + b - 1, "a * 2 + b - 1")]
    lines = []
    for label, val, expr in cands:
        if in_range(t, val):
            lines.append(print_int_stmt(label, expr, t))
    src = (HEAD + HELPERS + "fn main() -> !void {\n"
           + f"    let a: {t} = {a};\n    let b: {t} = {b};\n"
           + "".join(lines) + "}\n")
    return "arith", src


def fam_wide(rng, i):
    """i64/u64 边界值的**不越界**运算：2^31 / 2^32 / 2^63-1 / 负值。"""
    kind = rng.choice(["i64", "u64"])
    if kind == "i64":
        a = rng.choice([2147483647, -2147483648, 4294967296, -4294967296, 9223372036854775807,
                        -9223372036854775807, 1099511627776, -1099511627776, 1, 0, -1])
        b = rng.choice([1, -1, 2, -2, 4096, -4096, 2147483647, -2147483648, 4294967296])
    else:
        a = rng.choice([2147483648, 4294967295, 4294967296, 9223372036854775807, 9223372036854775808,
                        18446744073709551615, 1099511627776, 1, 0])
        b = rng.choice([1, 2, 4096, 2147483647, 4294967296, 9223372036854775807])
    lines = []
    for label, val, expr in [("add", a + b, "a + b"), ("sub", a - b, "a - b"),
                             ("xor", None, "a ^ b"), ("and", None, "a & b"), ("or", None, "a | b")]:
        if val is None or in_range(kind, val):
            lines.append(print_int_stmt(label, expr, kind))
    lines.append(print_int_stmt("shr", "a >> 3", kind))
    if in_range(kind, a * 2):
        lines.append(print_int_stmt("shl1", "a << 1", kind))
    if kind == "i64":
        lines.append(print_int_stmt("to_u64", "(a as u64) >> 1", "u64"))
    else:
        lines.append(print_int_stmt("to_i64", "(a as i64) >> 1", "i64"))
    src = (HEAD + HELPERS + "fn main() -> !void {\n"
           + f"    let a: {kind} = {a};\n    let b: {kind} = {b};\n"
           + "".join(lines) + "}\n")
    return "wide", src


def fam_cast(rng, i):
    """`as` 在全宽矩阵上的截断/符号扩展（C 语义）。"""
    f = rng.choice(INT_TYPES)
    t = rng.choice(INT_TYPES)
    v = values_for(f, rng)
    # 反例价值最高的几个组合固定保留：窄化负值、宽化负值、跨符号
    lines = []
    src = (
        HEAD + HELPERS + "fn main() -> !void {\n"
        f"    let x: {f} = {v};\n"
        + print_int_stmt(f"cast_{f}_{t}", f"x as {t}", t)
        + print_int_stmt(f"back_{f}_{t}", f"(x as {t}) as i64", "i64")
        + print_int_stmt("wide", f"(x as {t}) as i64", "i64")
        + "}\n"
    )
    return "cast", src


def fam_cmp(rng, i):
    """比较：有符号（i64）与无符号（u64/usize）两种车道，全部 6 个运算符。"""
    signed = rng.random() < 0.5
    if signed:
        t = rng.choice(["i64", "i64", "i32", "i16", "i8"])
        a = values_for(t, rng)
        b = values_for(t, rng)
    else:
        t = rng.choice(["u64", "u64", "usize", "u32"])
        if t == "usize":
            a = rng.choice([0, 1, 9223372036854775808, 18446744073709551615, 4294967296])
            b = rng.choice([0, 1, 9223372036854775807, 18446744073709551614, 2147483648])
        else:
            a = values_for(t, rng)
            b = values_for(t, rng)
    lines = []
    for op, nm in (("<", "lt"), ("<=", "le"), (">", "gt"), (">=", "ge"), ("==", "eq"), ("!=", "ne")):
        lines.append(f'    pb("{nm}", a {op} b);\n')
    if not signed:
        lines.append('    pb("lt0", a < 1);\n')
    src = HEAD + HELPERS + "fn main() -> !void {\n" + f"    let a: {t} = {a};\n    let b: {t} = {b};\n" + "".join(lines) + "}\n"
    return "cmp", src


def fam_shift(rng, i):
    """移位：**不越界**的移位（左移结果留在声明宽度内由参考实现接受；越界左移是 C UB，
    参考实现按 32 位截断而本后端是 64 位 —— 那是整数模型的已知边界，见文件头）。"""
    t = rng.choice(["u64", "u64", "i64", "i32", "u32"])
    w = WIDTH[t]
    amt = rng.randrange(0, w)
    base_pool = [1, 2, 3, 5] if w >= 32 else [1, 2, 3]
    base = rng.choice(base_pool)
    while base * (1 << amt) not in (0,) and not in_range(t, base * (1 << amt)):
        amt = rng.randrange(0, w)
    lines = [f"    let one: {t} = {base};\n"]
    lines.append(print_int_stmt("shl", f"one << {amt}", t))
    lines.append(print_int_stmt("shr", f"one >> {amt}", t))
    lines.append(print_int_stmt("shl0", "one << 0", t))
    lines.append(print_int_stmt("shr1", "one >> 1", t))
    lines.append(print_int_stmt("shr_all", f"one >> {w - 1}", t))
    src = HEAD + HELPERS + "fn main() -> !void {\n" + "".join(lines) + "}\n"
    return "shift", src


def fam_divmod(rng, i):
    """除法/取模：四种符号组合 + 大值 + 除 1。"""
    a = rng.choice([7, -7, 100, -100, 1000, -1000, 2147483647, -2147483647, 1099511627776, -1099511627776])
    b = rng.choice([3, -3, 2, -2, 1, 7, -7, 5, -5]) if a > 0 else rng.choice([3, -3, 2, -2, 1, 5])
    lines = [
        f"    let a: i64 = {a};\n",
        f"    let b: i64 = {b};\n",
        '    p("div=", a / b);\n',
        '    p("mod=", a % b);\n',
        '    p("div1=", a / 1);\n',
        '    p("mod1=", a % 1);\n',
        '    p("divbig=", a / 4096);\n',
        '    p("modbig=", a % 4096);\n',
    ]
    src = HEAD + HELPERS + "fn main() -> !void {\n" + "".join(lines) + "}\n"
    return "divmod", src


def fam_struct(rng, i):
    """结构体：按值传参 / &S / &mut S / 嵌套 / 返回结构体 / 方法。"""
    shape = rng.choice(["byval", "byref", "bymut", "nested", "ret", "method"])
    n = rng.randint(1, 3)
    fields = ", ".join(f"f{k}: i32" for k in range(n))
    inits = ", ".join(f"f{k}: {rng.randint(-50, 50)}" for k in range(n))
    sums = " + ".join(f"s.f{k}" for k in range(n))
    rs = rng.randint(-20, 20)
    if shape == "byval":
        fns = (f"struct S {{\n    {fields}\n}}\n\n"
               f"fn take(s: S) -> i32 {{\n    return {sums};\n}}\n\n")
        call = "take(s)"
    elif shape == "byref":
        fns = (f"struct S {{\n    {fields}\n}}\n\n"
               f"fn peek(s: &S) -> i32 {{\n    return {sums};\n}}\n\n")
        call = "peek(&s)"
    elif shape == "bymut":
        fns = (f"struct S {{\n    {fields}\n}}\n\n"
               f"fn bump(s: &mut S) -> i32 {{\n    s.f0 = s.f0 + {rs};\n    return {sums};\n}}\n\n")
        call = "bump(&mut s)"
    elif shape == "nested":
        fns = ("struct Inner {\n    v: i32\n}\n\n"
               "struct Outer {\n    a: i32\n    b: Inner\n}\n\n"
               "fn total(o: Outer) -> i32 {\n    return o.a + o.b.v;\n}\n\n")
        src = (HEAD + HELPERS + fns +
               "fn main() -> !void {\n"
               f"    let o: Outer = Outer {{ a: {rng.randint(-9, 9)}, b: Inner {{ v: {rng.randint(-9, 9)} }} }};\n"
               '    p("total=", total(o) as i64);\n'
               '    p("field=", o.b.v as i64);\n'
               "}\n")
        return "struct", src
    elif shape == "ret":
        fns = (f"struct S {{\n    {fields}\n}}\n\n"
               f"fn mk(k: i32) -> S {{\n    return S {{ {', '.join(f'f{j}: k + {j}' for j in range(n))} }};\n}}\n\n")
        src = (HEAD + HELPERS + fns +
               "fn main() -> !void {\n"
               f"    let s: S = mk({rng.randint(-30, 30)});\n"
               f'    p("sum=", ({sums}) as i64);\n'
               '    p("f0=", s.f0 as i64);\n'
               "}\n")
        return "struct", src
    else:
        fns = (f"struct S {{\n    {fields}\n\n"
               f"    fn sum(self: &S) -> i32 {{\n        return {sums.replace('s.', 'self.')};\n    }}\n\n"
               f"    fn bump(self: &mut S, k: i32) -> void {{\n        self.f0 = self.f0 + k;\n    }}\n}}\n\n")
        src = (HEAD + HELPERS + fns +
               "fn main() -> !void {\n"
               f"    var s: S = S {{ {inits} }};\n"
               '    p("sum=", s.sum() as i64);\n'
               f"    s.bump({rs});\n"
               '    p("after=", s.f0 as i64);\n'
               '    p("sum2=", s.sum() as i64);\n'
               "}\n")
        return "struct", src
    src = (HEAD + HELPERS + fns +
           "fn main() -> !void {\n"
           f"    var s: S = S {{ {inits} }};\n"
           f'    p("call=", {call} as i64);\n'
           f'    pu("len=", (@len("abc") as u64));\n'
           "}\n")
    return "struct", src


def fam_array(rng, i):
    """数组/切片：下标读写、@len、切片形参、for、数组按地址传。"""
    t = rng.choice(["i32", "i64", "u8", "u16", "u32", "u64"])
    n = rng.randint(1, 6)
    lo = 0 if t.startswith("u") else -20
    hi = 100 if t.startswith("u") else 20
    vals = [rng.randint(lo, hi) for _ in range(n)]
    elems = ", ".join(str(v) for v in vals)
    idx = rng.randrange(n)
    body = (HEAD + HELPERS +
           f"fn sum(xs: []{t}) -> {t} {{\n"
           f"    var s: {t} = 0;\n"
           "    for x in xs {\n        s = s + x;\n    }\n"
           "    return s;\n}\n\n"
           "fn main() -> !void {\n"
           f"    var a: [{n}]{t} = [{n}]{t}{{ {elems} }};\n"
           f'    pu("len=", (@len(a) as u64));\n'
           + print_int_stmt("elem", f"a[{idx}]", t)
           + f"    a[{idx}] = a[{idx}] + 1;\n"
           + print_int_stmt("elem2", f"a[{idx}]", t)
           + print_int_stmt("sum", "sum(a[0..])", t)
           + '    p("sum0=", (a[0] as i64));\n'
           + "}\n")
    return "array", body


def fam_forloop(rng, i):
    """for 循环与元素类型：数组/slice、嵌套、break/continue、逆序。"""
    t = rng.choice(["i32", "i64", "u8", "u64", "usize"])
    n = rng.randint(1, 5)
    lo = 0 if t.startswith("u") else -9
    hi = 40 if t.startswith("u") else 9
    vals = [rng.randint(lo, hi) for _ in range(n)]
    elems = ", ".join(str(v) for v in vals)
    src = (HEAD + HELPERS +
           "fn main() -> !void {\n"
           f"    let a: [{n}]{t} = [{n}]{t}{{ {elems} }};\n"
           f"    var s: {t} = 0;\n"
           "    for x in a {\n        s = s + x;\n    }\n"
           + print_int_stmt("sum", "s", t) +
           f"    var c: i64 = 0;\n"
           "    for x in a {\n"
           "        if (x == 0) {\n            c = c + 5;\n        } else {\n            c = c + 1;\n        }\n"
           "        if (c >= 2) {\n            break;\n        }\n"
           "    }\n"
           '    p("c=", c);\n'
           '    var i: usize = 0;\n'
           '    var acc: i64 = 0;\n'
           f"    while (i < {n}) {{\n        acc = acc + (a[i] as i64);\n        i = i + 1;\n    }}\n"
           '    p("while=", acc);\n'
           "}\n")
    return "forloop", src


def fam_enumpay(rng, i):
    """枚举 + 载荷（含**负载荷**：符号扩展最容易出错的地方）。"""
    neg = rng.random() < 0.5
    payload = rng.choice([-7, -1, 5, 42, 2147483647, -2147483648]) if neg else rng.choice([0, 1, 5, 42, 100])
    which = rng.randint(0, 2)
    src = (HEAD + HELPERS +
           "enum Op {\n    add\n    sub\n    number(i32)\n}\n\n"
           "fn eval(op: Op, a: i32) -> i32 {\n"
           "    match op {\n"
           "        .add => {\n            return a + 1;\n        }\n"
           "        .sub => {\n            return a - 1;\n        }\n"
           "        .number(n) => {\n            return a + n;\n        }\n"
           "    }\n}\n\n"
           "fn pick(k: i32) -> Op {\n"
           "    if (k == 0) {\n        return .add;\n    }\n"
           "    if (k == 1) {\n        return .sub;\n    }\n"
           f"    return .number({payload});\n"
           "}\n\n"
           "fn tag(op: Op) -> i32 {\n"
           "    match op {\n"
           "        .add => {\n            return 10;\n        }\n"
           "        .sub => {\n            return 20;\n        }\n"
           "        .number(n) => {\n            return n;\n        }\n"
           "    }\n}\n\n"
           "fn main() -> !void {\n"
           f"    let op: Op = pick({which});\n"
           '    p("eval=", eval(op, 100) as i64);\n'
           '    p("tag=", tag(op) as i64);\n'
           "    let op2: Op = .number(-3);\n"
           '    p("lit=", tag(op2) as i64);\n'
           '    p("eval2=", eval(op2, 7) as i64);\n'
           "}\n")
    return "enumpay", src


def fam_errset(rng, i):
    """错误集 + 载荷（含负载荷）+ try/catch + try{} 块。"""
    payload = rng.choice([-9, -1, 0, 5, 42])
    which = rng.randint(0, 3)
    src = (HEAD + HELPERS +
           "error Fail {\n    missing: i32\n    denied\n}\n\n"
           "fn go(k: i32) -> Fail!i32 {\n"
           "    if (k == 1) {\n        return error.missing(7);\n    }\n"
           "    if (k == 2) {\n        return error.denied;\n    }\n"
           f"    if (k == 3) {{\n        return error.missing({payload});\n    }}\n"
           "    return 11;\n"
           "}\n\n"
           "fn relay(k: i32) -> Fail!i32 {\n    return try go(k);\n}\n\n"
           "fn use_it(k: i32) -> i32 {\n"
           "    let v = relay(k) catch |e| {\n"
           "        return match e {\n"
           "            .missing(code) => {\n                code * 2\n            }\n"
           "            .denied => {\n                -1\n            }\n"
           "        };\n"
           "    };\n"
           "    return v + 1;\n"
           "}\n\n"
           "fn blk(k: i32) -> Fail!void {\n"
           "    try {\n"
           "        let v = go(k);\n"
           '        p("blk=", v as i64);\n'
           "    }\n}\n\n"
           "fn main() -> !void {\n"
           f"    p(\"ok=\", use_it({which}) as i64);\n"
           "    p(\"ok4=\", use_it(4) as i64);\n"
           "    p(\"ok1=\", use_it(1) as i64);\n"
           "    blk(3) catch |e| {\n"
           "        match e {\n"
           "            .missing(code) => {\n                p(\"catchpx=\", code as i64);\n            }\n"
           "            .denied => {\n                io.println(\"catch=denied\");\n            }\n"
           "        }\n"
           "    };\n"
           "    blk(4) catch |e| {\n"
           "        io.println(\"blk4=fail\");\n"
           "    };\n"
           "}\n")
    return "errset", src


def fam_defer(rng, i):
    """defer：顺序（LIFO）、在循环里、在 return 前、改局部变量。"""
    n = rng.randint(1, 3)
    labels = ["A", "B", "C"][:n]
    defers = "".join(f'    defer io.println("d{k}");\n' for k in labels)
    src = (HEAD + HELPERS +
           "fn work() -> void {\n" + defers +
           '    io.println("body");\n'
           "    io.println(\"tail\");\n}\n\n"
           "fn early(k: i32) -> i32 {\n"
           "    defer io.println(\"early-defer\");\n"
           "    if (k > 0) {\n        return k * 2;\n    }\n"
           "    return -1;\n}\n\n"
           "fn nested() -> void {\n"
           "    defer io.println(\"outer-defer\");\n"
           "    {\n"
           "        defer io.println(\"inner-defer\");\n"
           "        io.println(\"inner-body\");\n"
           "    }\n"
           "    io.println(\"outer-body\");\n}\n\n"
           "fn main() -> !void {\n"
           "    work();\n"
           f'    p("early=", early({rng.randint(-2, 2)}) as i64);\n'
           "    nested();\n"
           "}\n")
    return "defer", src


def fam_optional(rng, i):
    """可空：?T 的 if|v| / orelse / match / .? """
    v = rng.randint(-99, 99)
    src = (HEAD + HELPERS +
           "fn find(k: i32) -> ?i32 {\n"
           "    if (k > 0) {\n        return k * 3;\n    }\n"
           "    return null;\n}\n\n"
           "fn main() -> !void {\n"
           f"    let a = find({abs(v) + 1});\n"
           "    if (a) |v| {\n        p(\"some=\", v as i64);\n    } else {\n        io.println(\"some=none\");\n    }\n"
           f"    let b = find({-abs(v) - 1});\n"
           "    if (b) |v| {\n        io.println(\"none=some\");\n    } else {\n        io.println(\"none=none\");\n    }\n"
           "    let c = b orelse 7;\n"
           '    p("orelse=", c as i64);\n'
           "    let d = a.?;\n"
           '    p("unwrap=", d as i64);\n'
           "}\n")
    return "optional", src


def fam_comptime(rng, i):
    """comptime：块值 / 循环 / 引用外层 const / comptime 数组长度。"""
    n = rng.randint(1, 5)
    m = rng.randint(2, 6)
    src = (HEAD + HELPERS +
           f"const N: usize = {n};\n\n"
           "const M: usize = comptime {\n    N * 2\n};\n\n"
           "const SUM: i32 = comptime {\n"
           "    var i: i32 = 0;\n    var acc: i32 = 0;\n"
           "    while (i < 5) {\n        acc = acc + i;\n        i = i + 1;\n    }\n"
           "    acc\n};\n\n"
           "fn main() -> !void {\n"
           '    pu("N=", N as u64);\n'
           '    pu("M=", M as u64);\n'
           '    p("SUM=", SUM as i64);\n'
           f"    let a: [{n}]i32 = [{n}]i32{{ {', '.join(['1'] * n)} }};\n"
           '    pu("alen=", (@len(a) as u64));\n'
           f"    let lit: i32 = comptime {{\n        {m} * {n} + 1\n    }};\n"
           '    p("lit=", lit as i64);\n'
           "}\n")
    return "comptime", src


def fam_strings(rng, i):
    """字符串：字面量转义 / @len / 拼接打印 / for c in s / 相等比较。"""
    lit = rng.choice(['"abc"', '"a\\tb"', '"x\\ny"', '"q\\"q"', '"z\\\\z"', '"\\x41\\x42"', '"\\u{4e2d}"'])
    src = (HEAD + HELPERS +
           "fn main() -> !void {\n"
           f"    let s = {lit};\n"
           '    pu("len=", (@len(s) as u64));\n'
           '    io.print("s=");\n    io.println(s);\n'
           '    pu("lit_len=", (@len("hello") as u64));\n'
           '    pu("empty_len=", (@len("") as u64));\n'
           "}\n")
    return "strings", src


def fam_chars(rng, i):
    """char 字面量：可打印字符 / 转义 / 比较 / match / 迭代。"""
    c = rng.choice(["'a'", "'Z'", "'0'", "'\\t'", "'\\n'", "'\\x41'"])
    src = (HEAD + HELPERS +
           "fn rank(c: char) -> i32 {\n"
           "    if (c == 'a') {\n        return 1;\n    }\n"
           "    if (c == 'Z') {\n        return 2;\n    }\n"
           "    if (c == '\\t') {\n        return 3;\n    }\n"
           "    if (c == '\\n') {\n        return 4;\n    }\n"
           "    return 5;\n}\n\n"
           "fn main() -> !void {\n"
           f"    let c = {c};\n"
           '    p("rank=", rank(c) as i64);\n'
           '    pc("char=", c);\n'
           "    var n: i32 = 0;\n"
           "    n = n + rank('h') + rank('e') + rank('l');\n"
           '    p("iter=", n as i64);\n'
           "}\n")
    return "chars", src


def fam_method(rng, i):
    """方法调用：&self / &mut self / 方法返回结构体 / 方法调方法。"""
    a = rng.randint(-20, 20)
    b = rng.randint(-20, 20)
    src = (HEAD + HELPERS +
           "struct Vec2 {\n    x: i32\n    y: i32\n\n"
           "    fn dot(self: &Vec2, o: &Vec2) -> i32 {\n        return self.x * o.x + self.y * o.y;\n    }\n\n"
           "    fn shift(self: &mut Vec2, dx: i32) -> void {\n        self.x = self.x + dx;\n    }\n"
           "}\n\n"
           "fn main() -> !void {\n"
           f"    var v = Vec2 {{ x: {a}, y: {b} }};\n"
           '    let o = Vec2 { x: 2, y: 3 };\n'
           '    p("dot=", v.dot(&o) as i64);\n'
           "    v.shift(5);\n"
           '    p("x=", v.x as i64);\n'
           '    p("again=", v.dot(&o) as i64);\n'
           "}\n")
    return "method", src


def fam_mutparam(rng, i):
    """`mut` 形参：标量/结构体是**副本**，切片是**引用**。"""
    k = rng.randint(-9, 9)
    vals = ", ".join(str(rng.randint(0, 9)) for _ in range(4))
    src = (HEAD + "struct P {\n    n: i32\n}\n\n" + HELPERS +
           "fn bump_scalar(mut x: i32) -> i32 {\n    x = x + 1;\n    return x;\n}\n\n"
           "fn bump_struct(mut p: P) -> i32 {\n    p.n = p.n + 1;\n    return p.n;\n}\n\n"
           "fn bump_slice(mut xs: []i32) -> void {\n    xs[0] = xs[0] + 100;\n}\n\n"
           "fn main() -> !void {\n"
           f"    var v: i32 = {k};\n"
           '    p("scalar=", bump_scalar(v) as i64);\n'
           '    p("v=", v as i64);\n'
           f"    var q: P = P {{ n: {k} }};\n"
           '    p("struct=", bump_struct(q) as i64);\n'
           '    p("q=", q.n as i64);\n'
           f"    var a: [4]i32 = [4]i32{{ {vals} }};\n"
           '    p("before=", a[0] as i64);\n'
           "    bump_slice(a[0..]);\n"
           '    p("after=", a[0] as i64);\n'
           "}\n")
    return "mutparam", src


def fam_heap(rng, i):
    """堆指针：heap_alloc/heap_free、非空/对齐/互不相等（不打印地址本身）。"""
    n = rng.choice([8, 16, 24, 64])
    src = (HEAD + "import std.mem;\n\n" + HELPERS +
           "fn main() -> !void {\n"
           f"    let p = mem.heap_alloc({n}) catch |e| {{\n        return;\n    }};\n"
           "    let a = unsafe { p as usize };\n"
           '    pb("nonnull=", a != 0);\n' 
           '    pu("align=", (a % 16) as u64);\n'
           "    let q = mem.heap_alloc(8) catch |e| {\n        return;\n    };\n"
           "    let b = unsafe { q as usize };\n"
           '    pb("distinct=", a != b);\n'
           "    mem.heap_free(p, " + str(n) + ");\n"
           "    mem.heap_free(q, 8);\n"
           '    io.println("freed");\n'
           "}\n")
    return "heap", src


def fam_kwname(rng, i):
    """**名字里含关键字子串**的标识符（`my_struct` / `interface_count` / `classify` / `shared_v`
    / `dyn_count` / `fnord` / `errorish` / `impl_x`）。
    这一类曾经整份源码编译失败：`kw_at` 是纯前缀比较，`my_struct` 里的 `struct` 被当成关键字，
    "预扫描 struct 声明"把后面的 `(x: i32)` 当结构体体解析 → `calc: bad expression`（M3-213 修）。
    这一族是那条修复的**持续回归保护**，也顺带覆盖"关键字作为更长标识符的前缀/后缀"两种位置。
    """
    names = ["my_struct", "struct_count", "interface_x", "impl_y", "classify", "shared_v",
             "dyn_count", "fnord", "errorish", "module_info", "import_wrap", "returner",
             "whileish", "iffy", "matcher", "constable"]
    rng.shuffle(names)
    picked = names[:3]
    k = rng.randint(1, 9)
    body = []
    for nm in picked:
        body.append(f"fn {nm}(x: i32) -> i32 {{\n    return x + {k};\n}}\n")
    calls = "".join(f'    p("{nm}=", {nm}({rng.randint(0, 20)}) as i64);\n' for nm in picked)
    src = (HEAD + HELPERS + "".join(body) + "fn main() -> !void {\n" + calls + "}\n")
    return "kwname", src


def fam_deepexpr(rng, i):
    """深层括号 + 混合运算符：优先级与结合性（`& | ^ << >>` 与 `+ - * / %` 的层次）。"""
    a = rng.randint(1, 40)
    b = rng.randint(1, 9)
    c = rng.randint(1, 9)
    d = rng.randint(1, 9)
    exprs = [
        f"(({a} + {b}) * {c} - {d})",
        f"({a} | {b}) & ({c} ^ {d})",
        f"(({a} << {b % 4}) >> {c % 3})",
        f"({a} + {b} * {c} - {d} / {b})",
        f"((({a} - {b}) * ({c} + {d})) % 97)",
        f"({a} * ({b} + ({c} * ({d} + 1))))",
    ]
    body = "".join(f'    p("e{idx}=", {e} as i64);\n' for idx, e in enumerate(exprs))
    src = HEAD + HELPERS + "fn main() -> !void {\n" + body + "}\n"
    return "deepexpr", src


def fam_u64ops(rng, i):
    """**u64 高半区**的 `>> / % / <` 经形参、字段、`as` 传递（M3-210 修的静默错值的回归保护：
    以前一律按有符号发 `sar`/`cqo; idiv`，`u64_max >> 3` 会得到 u64_max）。"""
    v = rng.choice([18446744073709551615, 9223372036854775808, 9223372036854775809,
                    18446744073709551000])
    k = rng.choice([1, 3, 7, 17])
    src = (HEAD + HELPERS +
           "struct Big {\n    w: u64\n}\n\n"
           "fn shr3(u: u64, n: u64) -> u64 {\n    return u >> n;\n}\n\n"
           "fn gt0(u: u64) -> bool {\n    return u > 0;\n}\n\n"
           "fn main() -> !void {\n"
           f"    let a: u64 = {v};\n"
           f'    pu("shr=", a >> {k});\n'
           f'    pu("div=", a / {k});\n'
           f'    pu("mod=", a % {k});\n'
           f'    pu("viaparam=", shr3(a, {k}));\n'
           '    pb("gt0=", gt0(a));\n'
           f'    pb("ltself=", a < {v});\n'
           f"    var b: Big = Big {{ w: {v} }};\n"
           '    pb("field_gt=", b.w > 0);\n'
           f'    pu("field_shr=", b.w >> {k});\n'
           '    let c = a as u64;\n'
           '    pb("cast_gt=", c > 0);\n'
           "}\n")
    return "u64ops", src


def fam_errprop(rng, i):
    """`return try f();` 链 + 载荷透传（错误通道最易错的地方）。"""
    code = rng.randint(1, 200)
    depth = rng.randint(2, 4)
    body = []
    for d in range(depth, 0, -1):
        inner = f"try_l{d + 1}" if d < depth else "leaf"
        body.append(
            f"fn try_l{d}(x: i32) -> E!i32 {{\n"
            f"    let v = {inner}(x) catch |e| {{\n        return e;\n    }};\n"
            f"    return v + {d};\n"
            "}\n\n")
    body.append(
        "fn leaf(x: i32) -> E!i32 {\n"
        f"    if (x % 2 == 0) {{\n        return error.too_big({code});\n    }}\n"
        "    return x;\n}\n\n")
    src = (HEAD + "error E {\n    too_big: i32\n    empty\n}\n\n" + HELPERS +
           "".join(body) +
           "fn main() -> !void {\n"
           "    let a = try_l1(7) catch |e| {\n        io.println(\"err\");\n        return;\n    };\n"
           '    p("ok=", a as i64);\n'
           "    let b = try_l1(8) catch |e| {\n        match e {\n"
           '            .too_big(v) => {\n                p("payload=", v as i64);\n            }\n'
           '            .empty => {\n                io.println("empty");\n            }\n'
           "        }\n        return;\n    };\n"
           '    p("unreachable=", b as i64);\n'
           "}\n")
    return "errprop", src


FAMILIES = {
    "arith": fam_arith,
    "wide": fam_wide,
    "cast": fam_cast,
    "cmp": fam_cmp,
    "shift": fam_shift,
    "divmod": fam_divmod,
    "struct": fam_struct,
    "array": fam_array,
    "forloop": fam_forloop,
    "enumpay": fam_enumpay,
    "errset": fam_errset,
    "defer": fam_defer,
    "optional": fam_optional,
    "comptime": fam_comptime,
    "strings": fam_strings,
    "chars": fam_chars,
    "method": fam_method,
    "mutparam": fam_mutparam,
    "heap": fam_heap,
    "kwname": fam_kwname,
    "deepexpr": fam_deepexpr,
    "u64ops": fam_u64ops,
    "errprop": fam_errprop,
}


# ---------------------------------------------------------------------------- 驱动

def main():
    ap = argparse.ArgumentParser(description="生成用于 --cc=self 差分测试的合法 Z 程序。")
    ap.add_argument("--out", default="/tmp/zself-gen", help="输出目录（会被清空重建）")
    ap.add_argument("-n", "--per-family", type=int, default=30, help="每个族生成多少个程序（默认 30）")
    ap.add_argument("--seed", type=int, default=20261113, help="确定性种子")
    ap.add_argument("--families", default=",".join(FAMILIES), help="逗号分隔的族名")
    ap.add_argument("--check", action="store_true", help="用 ./z check 过滤掉参考实现不接受的程序")
    ap.add_argument("--jobs", type=int, default=8, help="检查并发数")
    ap.add_argument("--list-families", action="store_true", help="列出族名后退出")
    args = ap.parse_args()

    if args.list_families:
        print("\n".join(FAMILIES))
        return 0

    fams = [f.strip() for f in args.families.split(",") if f.strip()]
    unknown = [f for f in fams if f not in FAMILIES]
    if unknown:
        print("gen: unknown family %s (known: %s)" % (",".join(unknown), ",".join(FAMILIES)), file=sys.stderr)
        return 2

    out = args.out
    if os.path.isdir(out):
        shutil.rmtree(out)
    os.makedirs(out, exist_ok=True)

    written = []
    for fam in fams:
        rng = random.Random("%s/%s" % (args.seed, fam))
        for i in range(args.per_family):
            kind, src = FAMILIES[fam](rng, i)
            name = "g_%s_%03d.z" % (fam, i)
            path = os.path.join(out, name)
            with open(path, "w") as f:
                f.write(src)
            written.append(path)

    rejected = []
    if args.check:
        import concurrent.futures as cf
        zroot = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
        z = os.path.join(zroot, "z")

        def check(p):
            r = subprocess.run([z, "check", p], capture_output=True, text=True)
            return p, r.returncode, (r.stdout + r.stderr)

        with cf.ThreadPoolExecutor(max_workers=args.jobs) as ex:
            for p, rc, log in ex.map(check, written):
                if rc != 0:
                    rejected.append((p, log.strip().splitlines()[:2]))
        for p, log in rejected:
            os.unlink(p)
            print("gen: DROPPED %s (reference check failed: %s)" % (os.path.basename(p), " / ".join(log)), file=sys.stderr)

    kept = len(written) - len(rejected)
    print("gen: wrote %d programs (%d families x %d, seed %s) to %s; kept %d, dropped %d (invalid Z)" %
          (kept, len(fams), args.per_family, args.seed, out, kept, len(rejected)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
