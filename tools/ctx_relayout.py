#!/usr/bin/env python3
"""改动 `FE_MAX_*` 上限后，按 ctx 布局断言**自动重算** `FE_CTX_*` 偏移。

用法：
    python3 tools/ctx_relayout.py                 # 用内置的 NEW 宽度
    python3 tools/ctx_relayout.py FE_MAX_FNS=512  # 只改某一项

原理：`std/selfexpr.z` 里那两条布局断言（"per-符号表首尾相接"/"数据段与重定位区
必须落在定宽表区之后"）本身就是这套布局的**唯一权威描述**。本脚本把它们解析成方程，
反复"解一条、改一个常量"，直到所有等式成立；最后由 `z check` + 运行时断言二次把关。

为什么需要它：这些偏移是 70+ 个字面量常量，手工重编号极易漏（M3-288 里漏过
`PSRET/PSREG/CALLSRET` 的链式关系，被运行时断言抓到两次）。
"""
import io,re,sys
P='/home/ZLanguage/std/selfexpr.z'
t=io.open(P,encoding='utf-8').read()
# 新宽度
NEW={'FE_MAX_FNS':512,'FE_MAX_SYMS':256,'FE_MAX_STRUCTS':32,'FE_MAX_ERRORS':16}
for k,v in NEW.items():
    t=re.sub(r'const %s: usize = \d+;'%k,'const %s: usize = %d;'%(k,v),t)
def consts(txt):
    c={}
    for m in re.finditer(r'const (FE_[A-Z_0-9]+|CT_MAX_ARR): usize = (\d+);', txt):
        c[m.group(1)]=int(m.group(2))
    c['FE_CTX_E_PW_N']=eval(re.search(r'const FE_CTX_E_PW_N: usize = ([^;]+);',txt).group(1),{},c)
    return c
# 收集条件
def conds(txt):
    out=[]
    for start in ['if (FE_CTX_VBASE != FE_CTX_VKIND + FE_MAX_SYMS','if (FE_CTX_DATA_LEN < FE_CTX_POOL_END']:
        i=txt.index(start); j=txt.index(') {',i)
        out += [x.strip() for x in txt[i+4:j].replace('\n',' ').split(' or ')]
    return out
for _ in range(40):
    c=consts(t); changed=False
    for cond in conds(t):
        try:
            ok = not eval(cond,{},c)
        except Exception:
            continue
        if ok: continue
        m=re.match(r'(FE_CTX_[A-Z_0-9]+) != (.+)$',cond)
        if m:
            tgt=m.group(1); val=int(eval(m.group(2),{},c))
            t=re.sub(r'const %s: usize = \d+;'%tgt,'const %s: usize = %d;'%(tgt,val),t)
            changed=True; continue
        m=re.match(r'(FE_CTX_[A-Z_0-9]+) < (.+)$',cond)
        if m:
            tgt=m.group(1); val=int(eval(m.group(2),{},c))
            t=re.sub(r'const %s: usize = \d+;'%tgt,'const %s: usize = %d;'%(tgt,val),t)
            changed=True; continue
        m=re.match(r'(FE_CTX_[A-Z_0-9]+) \+ (\d+) > (FE_CTX_[A-Z_0-9]+)$',cond)
        if m:
            tgt=m.group(3); val=int(eval(m.group(1),{},c))+int(m.group(2))
            t=re.sub(r'const %s: usize = \d+;'%tgt,'const %s: usize = %d;'%(tgt,val),t)
            changed=True; continue
        print("UNHANDLED:",cond)
    if not changed: break
c=consts(t)
bad=[cond for cond in conds(t) if (lambda: (lambda r: r)(False))() ]
bad=[]
for cond in conds(t):
    try:
        if eval(cond,{},c): bad.append(cond)
    except Exception as e: bad.append(cond+' <ERR>')
print("剩余断言失败:", len(bad))
for b in bad[:6]: print("  ",b)
print("SIZE =", c['FE_CTX_SIZE'], " ctx bytes =", c['FE_CTX_SIZE']*8)
io.open(P,'w',encoding='utf-8').write(t)
