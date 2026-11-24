#!/usr/bin/env python3
"""块作用域泄漏扫描器（M3-288）。

背景：后端源码大量依赖"块内声明在块外仍可见"（见 docs/spec-compliance.md 附 425/427）。
真正的词法作用域必须清理这些泄漏，否则加 `ns` 恢复会把后端自己编译坏。

本工具机械列出嫌疑：某个 `let/var NAME` 的**包围块在后续使用之前就关闭**，
且中间**没有同名重新声明**（有重新声明的，后续使用可能指新变量）。

用法：python3 tools/leak_scan.py [文件]

**已知局限（务必知道）**：花括号深度按"逐行计数"估算，对
`if (...) { ... } else { ... }` 跨行链、以及同一行里多个 `{}` 的情形会算偏；
已知漏报一例（`fe_block` 里的 `jout`：块内声明、块外 `put32le` 使用）。
所以它是**辅助**工具，不是判据 —— 真判据是"加作用域后自举能不能过"。
"""
import io, re, sys

def strip_strings_and_comments(line):
    out = []; ins = False; k = 0
    while k < len(line):
        ch = line[k]
        if ins:
            if ch == '\\':
                k += 2; continue
            if ch == '"':
                ins = False
            k += 1; continue
        if ch == '"':
            ins = True; k += 1; continue
        if ch == '/' and k + 1 < len(line) and line[k + 1] == '/':
            break
        out.append(ch); k += 1
    return ''.join(out)

def main():
    path = sys.argv[1] if len(sys.argv) > 1 else 'std/selfexpr.z'
    src = io.open(path, encoding='utf-8').read().split('\n')
    fns = []
    for i, l in enumerate(src):
        m = re.match(r'^fn ([a-zA-Z_0-9]+)', l)
        if m:
            fns.append((i, m.group(1)))
    fns.append((len(src), '<eof>'))
    hits = []
    for k in range(len(fns) - 1):
        s, name = fns[k]; e = fns[k + 1][0]
        d = 0; depth = {}; code = {}
        for i in range(s, e):
            c = strip_strings_and_comments(src[i]); code[i] = c; depth[i] = d
            d += c.count('{') - c.count('}')
        for i in range(s, e):
            m = re.match(r'(\s*)(let|var)\s+([a-zA-Z_0-9]+)', src[i])
            if not m:
                continue
            var = m.group(3); dd = depth[i]
            if dd <= 1:
                continue
            redecl = False; use = None
            for j in range(i + 1, e):
                m2 = re.match(r'\s*(let|var)\s+([a-zA-Z_0-9]+)', src[j])
                if m2 and m2.group(2) == var:
                    redecl = True
                if depth[j] < dd and re.search(r'\b' + re.escape(var) + r'\b', code[j]):
                    use = j; break
            if use is not None and not redecl:
                hits.append((name, var, i + 1, use + 1, dd, depth[use]))
    print("泄漏嫌疑: %d" % len(hits))
    for r in hits:
        print("fn=%-22s var=%-10s decl=%5d use=%5d (depth %d -> %d)" % r)

if __name__ == '__main__':
    main()
