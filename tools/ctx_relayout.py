#!/usr/bin/env python3
"""改动 `FE_MAX_*` 上限后，按**表宽度有序走**重算 `FE_CTX_*` 偏移。

用法：
    python3 tools/ctx_relayout.py <输入 selfexpr.z> <输出 selfexpr.z>
    宽度在脚本顶部 `NEW` 里改（未列出的沿用文件里的现值）。

⚠️ **不要**改成"解布局断言"的写法。M3-288 第 12 轮试过：那两条运行时断言只覆盖了一部分
表，求解器会把 8 个表跨度（ST_OFF/ST_LEN/ST_NF、FLD_OFF/FLD_LEN、E_O/E_L/E_T、
FN_O/FN_L/FN_R/FN_F、SW→OVF_N→OVF_SITES）算成互相重叠，并让 `FE_CTX_SIZE` 小于
`FE_CTX_DATA_PTR` —— 结果是 ctx 堆块被写穿（ASan 抓到 `write of size 8, 2808 bytes
after a 344832-byte region`），表现为**静默失败**（rc=2 无诊断，或 SIGSEGV，取决于分配器运气）。
本脚本是"按声明顺序、逐表累加"的描述式走法，不存在那个自由度。

调用方仍需复核：`z check std/selfexpr.z` + 重建后端 + 跑 `tests/selfhost/run.sh`。
"""
import re,io,sys
SRC,DST=sys.argv[1],sys.argv[2]
NEW={'FE_MAX_FNS':1024,'FE_MAX_SYMS':1024,'FE_MAX_STRUCTS':32,'FE_MAX_ERRORS':16}
t=io.open(SRC,encoding='utf-8').read()
for k,v in NEW.items():
    t=re.sub(r'const %s: usize = \d+;'%k,'const %s: usize = %d;'%(k,v),t)
def cget(txt,name):
    m=re.search(r'const %s: usize = (\d+);'%name,txt); return int(m.group(1))
FNS=cget(t,'FE_MAX_FNS'); SYMS=cget(t,'FE_MAX_SYMS'); STS=cget(t,'FE_MAX_STRUCTS'); ERR=cget(t,'FE_MAX_ERRORS')
FLD=cget(t,'FE_MAX_FIELDS'); CONSTS=cget(t,'FE_MAX_CONSTS'); CTA=cget(t,'CT_MAX_ARR')
DEF=cget(t,'FE_MAX_DEFERS'); PATCHES=cget(t,'FE_MAX_PATCHES'); CALLS=cget(t,'FE_MAX_CALLS'); OVF=cget(t,'FE_MAX_OVF')
LDEPTH=cget(t,'FE_LDEPTH_MAX'); LSTRIDE=cget(t,'FE_LBRK_STRIDE')
# ordered (name,width)
lay=[('FE_CTX_ST_OFF',STS),('FE_CTX_ST_LEN',STS),('FE_CTX_ST_NF',STS),
     ('FE_CTX_FLD_OFF',STS*FLD),('FE_CTX_FLD_LEN',STS*FLD),
     ('FE_CTX_VKIND',SYMS),('FE_CTX_VBASE',SYMS),('FE_CTX_ARR',SYMS),('FE_CTX_U8SL',SYMS),('FE_CTX_ELEM',SYMS),
     ('FE_CTX_ENUMS',STS),
     ('FE_CTX_E_O',ERR),('FE_CTX_E_L',ERR),('FE_CTX_E_T',ERR),('FE_CTX_E_N',1),
     ('FE_CTX_FALL',1),('FE_CTX_SLOT',1),('FE_CTX_RET',1),('FE_CTX_PE',1),('FE_CTX_MAIN',1),('FE_CTX_LDEPTH',1),
     ('FE_CTX_INTRY',1),('FE_CTX_LCONT',4),('FE_CTX_LBRK',16),('FE_CTX_LBRKN',4),
     ('FE_CTX_FN_O',FNS),('FE_CTX_FN_L',FNS),('FE_CTX_FN_R',FNS),('FE_CTX_FN_F',FNS),('FE_CTX_FN_N',1),
     ('FE_CTX_LASTK',LDEPTH+1),('FE_CTX_E_PM',1),('FE_CTX_SRET',1),('FE_CTX_TAILK',1),('FE_CTX_TAILD',1),
     ('FE_CTX_POOL_END',0),      # right edge of fixed-table area
     ('FE_CTX_DATA_LEN',1),('FE_CTX_NPATCH',1),('FE_CTX_PATCH_SITES',PATCHES),('FE_CTX_PATCH_DATA',PATCHES),
     ('FE_CTX_PSRET',1),('FE_CTX_PSREG',1),('FE_CTX_CALLSRET',CALLS),
     ('FE_CTX_FN_V',FNS),('FE_CTX_RETV',1),('FE_CTX_RETE',1),('FE_CTX_IOIMP',1),
     ('FE_CTX_FLD_TO',STS*FLD),('FE_CTX_FLD_TL',STS*FLD),
     ('FE_CTX_DATA_PTR',1),('FE_CTX_U64W',SYMS),('FE_CTX_DEFER',2*DEF),
     ('FE_CTX_DEF_N',1),('FE_CTX_DEF_SAV',1),('FE_CTX_EINF',1),('FE_CTX_SPEND',1),('FE_CTX_RETS',1),
     ('FE_CTX_FN_S',FNS),
     ('FE_CTX_K_OFF',CONSTS),('FE_CTX_K_LEN',CONSTS),('FE_CTX_K_K',CONSTS),('FE_CTX_K_V',CONSTS),
     ('FE_CTX_K_AB',CONSTS),('FE_CTX_K_AL',CONSTS),('FE_CTX_K_ELEM',CONSTS*CTA),
     ('FE_CTX_SW',SYMS),
     ('FE_CTX_OVF_N',1),('FE_CTX_OVF_SITES',OVF),
     ('FE_CTX_ETO',SYMS),('FE_CTX_ETL',SYMS),('FE_CTX_FN_W',FNS),
     ('FE_CTX_E_PW',ERR+1),
     # M3-288 第 6 轮加进来、脚本一直没跟上的五张表（顺序照布局断言）：
     # LCONT2 = E_PW + E_PW_N；LBRK2 = LCONT2 + LDEPTH；LBRKN2 = LBRK2 + LDEPTH*STRIDE；
     # RETA = LBRKN2 + LDEPTH；RETU = RETA + 1；SIZE = RETU + 1
     ('FE_CTX_LCONT2',LDEPTH),('FE_CTX_LBRK2',LDEPTH*LSTRIDE),('FE_CTX_LBRKN2',LDEPTH),
     ('FE_CTX_RETA',1),('FE_CTX_RETU',1)]
off={}; cur=0
for name,w in lay:
    off[name]=cur
    if name=='FE_CTX_POOL_END': continue   # its value == cur (right edge)
    cur+=w
off['FE_CTX_SIZE']=cur
for name,_ in lay+[('FE_CTX_SIZE',0)]:
    t=re.sub(r'const %s: usize = \d+;'%name,'const %s: usize = %d;'%(name,off[name]),t)
io.open(DST,'w',encoding='utf-8').write(t)
print("POOL_END",off['FE_CTX_POOL_END'],"SIZE",off['FE_CTX_SIZE'],"ctx bytes",off['FE_CTX_SIZE']*8)
for k in ['FE_CTX_ST_OFF','FE_CTX_VKIND','FE_CTX_E_O','FE_CTX_E_N','FE_CTX_FN_O','FE_CTX_FN_N','FE_CTX_LASTK','FE_CTX_DATA_LEN','FE_CTX_PATCH_DATA','FE_CTX_CALLSRET','FE_CTX_FN_V','FE_CTX_FLD_TO','FE_CTX_DATA_PTR','FE_CTX_U64W','FE_CTX_DEFER','FE_CTX_FN_S','FE_CTX_K_OFF','FE_CTX_K_ELEM','FE_CTX_SW','FE_CTX_OVF_N','FE_CTX_OVF_SITES','FE_CTX_ETO','FE_CTX_ETL','FE_CTX_FN_W','FE_CTX_E_PW','FE_CTX_SIZE']:
    print(f"  {k:22s} {off[k]}")
