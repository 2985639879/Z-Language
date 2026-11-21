# `--cc=self`：错误载荷 > 32 位的施工图（3 例：`u64` / `str` / 结构体）

> 目标：翻掉 `error_payload.z`（`u64` 载荷）、`error_payload_void.z`（`str` 载荷）、
> `error_payload_aggregate.z`（结构体载荷）→ 语料 35/57 → 38/57。
> 本文只写**已核对过的源码事实**（行号/字节/断言），以及两条候选方案的取舍。
> **不要**为了翻用例而截断载荷 —— 那是静默错值，本仓库铁律禁止。

## 1. 现在的错误通道（实测事实）

`rdx = (载荷 << 32) | tag`，`rax = 0`（错误路径没有值）。载荷只剩**高 32 位**，
声明处就挡住了更宽的载荷 —— `std/selfexpr.z:7644`（`error Set { v: T }` 的预扫描）：

```
自 `error[E0901]: 错误载荷的类型 `<T>`：错误通道是 rdx = (载荷 << 32) | tag，
载荷只有**高 32 位**可用（只接受 i8/u8/i16/u16/i32/u32/bool）...`
```

三个用例各缺什么（读源码得出，不是猜）：

| 用例 | 声明 | 需要的载荷宽度 | 额外要求 |
|---|---|---|---|
| `error_payload.z` | `not_found: i32` / `denied` / **`retry_after: u64`** | 64 位 | `.retry_after(ms) => { let delay = ms; if (delay > 0) … }` —— 绑定 `ms` 必须是 **u64 宽度**（今天 payload 绑定一律按 i32：`FE_CTX_SW = 65`）；`relay` 里 `return try open(which);` 要**一层传播不丢载荷** |
| `error_payload_void.z` | `str` 载荷 | 16 位元组（ptr+len 两字） | 载荷不进寄存器的话得能"取回" |
| `error_payload_aggregate.z` | 结构体 `Code` 载荷 | n 个字 | 同上 |

**为什么不能"就当 32 位编译"**：`retry_after(5)` 这种小值确实装得下，但 `u64` 的大值会被截断
⇒ 程序算错而退出码仍然是 0 —— 这正是"静默错值"，比拒绝糟得多。

## 2. 两条候选方案

### 方案 A：第二个值通道（寄存器对）

- 窄载荷（≤32 位）不变：`rdx = (载荷 << 32) | tag`。
- 宽载荷：`rdx = tag`（载荷位清零）+ **`r11 = 完整 64 位载荷**（`str` 用 r11=ptr、r10=len）。
- 优点：不需要可写内存，不需要新段；改动集中在"抛/接/绑定"三处。
- 代价/风险：
  - `r11`/`r10` 在**同一条语句内**被字符串比较器（`:9907`）、十进制打印（`:9204`）、
    `text.find*`（`:10037`）当临时寄存器用。抛点到接点之间只有 `leave; ret` 与
    `jmp` 尾声（不发 helper 调用），所以**可用**，但这是一条必须写进注释、并被门禁钉住的约定。
  - 结构体载荷有 n 个字，寄存器装不下 ⇒ 方案 A 只解决 `u64` 与 `str`（2 例），
    `error_payload_aggregate` 仍需方案 B。

### 方案 B：可写静态暂存区（一次覆盖 3 例）

- 抛错时把载荷写进**一条固定记录**（`lea r11,[rip+scratch]`，写入 tag + 载荷字），
  `rdx` 只带 tag；接错时从记录里搬进绑定槽。
- 为什么可行（语义上）：错误不会**嵌套**到"旧载荷还没被接住就又抛一个" —— `catch` 在
  handler 入口**立即**把 tag/载荷搬进局部槽（`FE_CTX_E_PM` 那套现有代码就是立刻拆 rdx）。
- **今天的硬阻碍（实测）**：ELF 写出器只有一个 `PT_LOAD`，标志 `PF_R | PF_X = 5`
  —— **不可写**（`std/selfelf.z:278-287`，`put32(buf, ehdr_size + 4, 5)`）。
  往 `.rodata` 写会 SIGSEGV。所以方案 B **必须先加一个可写段**：
  - ELF：第二个 `PT_LOAD`（`PF_R | PF_W = 6`），数据页按 0x1000 对齐，`p_offset/p_vaddr` 同余；
  - PE：`.data` 节要带 `IMAGE_SCN_MEM_WRITE`（`std/selfpe.z` 的节特性位，需核）。
- 代价：ELF/PE 写出器各动一处结构性代码（段表/节表），并且**真机 PE 需要重验**（M3-282…287 的教训：
  结构检查发现不了运行期问题）。

## 3. 无论哪个方案都必须做的（共同的"骨架"）

1. **每变体载荷布局表**。今天是"有载荷/无载荷"一张位图（`FE_CTX_E_PM`，`:5605`）。
   要区分 i32 / u64 / str / struct(n) 就得再来一张 per-variant 表（`FE_MAX_ERRORS = 8` → 8 个字）。
   **布局约束（实测）**：定宽表区右端 `FE_CTX_POOL_END = 455`（`= FE_CTX_TAILD + 1`），
   插 8 个字会把 `FE_CTX_DATA_LEN` 之后**所有**常量（NPATCH / PATCH_* / PSRET / PSREG /
   CALLSRET / FN_V / RETV / RETE / IOIMP / FLD_* / DATA_PTR / U64W / … / FE_CTX_SIZE = 1213）
   整体后移，`compile_fn_core` 的静态断言链（`:3732-3745`、`:3769`）必须同步改。
   **一次改完，别分几次**（断言链就是为"改漏一处立刻干净失败"而存在的）。
2. **抛点**：`return error.V(name)` 的载荷求值后按宽度交给通道；`rax` 仍置 0。
3. **接点**：`catch |e|` 拆 tag + 载荷；`FE_CTX_SW`（宽度）要按变体布局登记
   （`u64` ⇒ 64，`str` ⇒ 两槽），否则 `delay > 0` 这类比较会按 32 位做。
4. **传播**：`return try f(...)`（`std/selfexpr.z:12279` 一带）与 `try` 语句路径只搬 rax/rdx —— 方案 A 要确认
   不碰 r10/r11；方案 B 因为载荷在静态记录里，传播天然无损。
5. **`match` 绑定**：`.variant(bind)` 的绑定槽宽度跟着变体布局走（今天是 i32 硬编码，`std/selfexpr.z:13219` 的 `FE_CTX_SW = 65`）。

## 4. 施工顺序（建议）

1. **骨架 + `u64`（方案 A 的最小面）**：per-variant 布局表（只区分 i32 / u64）+ 抛/接/绑定宽度 +
   `error_payload.z` 翻掉（1 例）。这一步不动段表，风险最低。
2. **`str`（方案 A 双寄存器）**：r11=ptr、r10=len + 绑定两槽 ⇒ `error_payload_void.z`（1 例）。
3. **可写段（方案 B 的前置）**：ELF 第二个 `PT_LOAD(PF_R|PF_W)` + PE `.data` 可写 ⇒ 真机重验。
4. **结构体载荷（方案 B）**：静态记录 + `error_payload_aggregate.z`（1 例）。

## 5. 边界探针（与功能同批，缺一不可）

| 探针 | 期望 |
|---|---|
| `error E { big: u64 }` 抛 `0x1_0000_0001`，catch 里 `match .big(v) => { v }` 打印 | **必须原样打出** 4294967297（截断成 1 就是静默错值） |
| `error E { s: str }` 抛 `"hello"`，catch 绑定后 `io.print(s)` | 逐字节一致 |
| 结构体载荷逐字段比对 | 逐字节一致 |
| `try` 两跳传播后再匹配载荷 | 逐字节一致（载荷不丢） |
| 载荷宽度与绑定运算混用（`u64` 载荷 `>` 大常量） | 逐字节一致（不能按 32 位比较） |
| 变体布局表满 / 声明载荷类型未知 | **具名** E0901，零二进制 |

## 6. 现状

- 3 例仍全部**具名拒绝**（不是沉默）：诊断原文见 `docs/self-hosting.md` 的分桶表。
- 机器分桶里它们是三格 `other:error-E0901-{u64,str,Code}`（诊断随类型不同），成因同一件。

## 7. 落地记录（M3-288）：第 1 步（`u64`）已完成

按 §4 的顺序先只做了第 1 步（骨架 + 64 位载荷），**没有**动段表。

### 7.1 实际改法

| 处 | 改动 |
|---|---|
| 载荷分类 | 新增 `fe_err_payload_kind()`：`0` = 不支持（结构体/数组/`str`/切片）、`1` = ≤32 位、`2` = 64 位（`u64`/`i64`/`usize`）。`fe_err_payload_ok` 变成它的薄包装 |
| ctx | 新增 `FE_CTX_E_PW`（`[FE_MAX_ERRORS]` 每变体载荷种类）插在 `FN_W` 之后（**只改 SIZE 与两条断言**，不平移其它表）。`fe_ctx_zero()` 数组 1374 → 1382 |
| 抛点 | `return error.X(payload)`：宽载荷 `mov r11,rax`（完整 64 位）+ `edx = tag`；窄载荷保持原样并把载荷 `movsxd r11,ecx` **镜像**过去 |
| 重抛点 | `return e;`：载荷槽 → `mov r11,rcx` 镜像（槽里已是 64 位形态） |
| 接错点 ×4 | `catch |e|`：`mov rax,rdx; shr rax,32; movsxd rax,eax` → **`mov rax,r11`**（只有一种读法） |
| 绑定宽度 | `match` arm 的 `.variant(bind)`：`FE_CTX_SW` 按变体种类登记 64（宽）或 65（窄 i32） |

### 7.2 为什么"窄载荷镜像 + 接错点只读 r11"比"运行时按 tag 分派"好

分派方案要在每个接错点按 tag 比较、跳宽窄两条路（4 个点 × 每个宽变体 3 条指令），
而且**窄路径的字节完全不变**看起来更"安全"；但代价是"同一件事有两份读法"。
镜像方案把差异收在**抛点**（2 处，变体静态可知），接错点只剩一种读法 —— 与本仓库
"同一事实只留一份判据"的教训一致。窄载荷的语义等价性由 `shr+movsxd` ≡ `movsxd` 直接保证，
并由门禁 98 的负 i32 载荷探针钉住。

### 7.3 落地时踩到的坑（写下来免得重犯）

`compile_fn_core` 里有**两份**逐字重复的 ctx 布局断言链（`:3732` 与 `:3769`）。
改了常量只同步其中一份时，另一份会**静默 `return 0`** —— 表现是
`calc: no output produced (see the named diagnostic above, if any)` 而**上面什么都没有**，
连 `hello.z` 都编不出来。定位办法：最小程序 `hello.z` 也失败 ⇒ 不是语言形状问题而是
后端自身不变量失败。（这份"断言失败 = 静默"本身是个应当修的可观测性缺陷，记在这里。）

### 7.4 门禁实证（真跑数字）

- `error_payload.z`（`retry_after: u64`）：与参考 **stdout 逐字节 + 退出码一致**。
- 新探针：载荷 `0x1_0000_0001` 打印出 **4294967297**（不是 1）、负 i32 载荷 `-7` 按符号扩展、
  `try` 一跳传播不丢载荷 —— 三条都与参考一致（门禁 98 块）。
- `tools/ccself_report.sh`：**compiles 36/57, identical 36/57**（原 35）。
- `tools/ccself_diff.sh`：**identical 88, differs 0, refused 21, refused-unnamed 0**（原 87/0/22/0）。
- 下限 `ccself_floor.txt` 35 → **36**。

### 7.5 还剩什么

`str` 与结构体载荷（2 例）仍然**具名拒绝**，卡在 §2 方案 B 的前置：**可写静态区**
（ELF 第二个 `PT_LOAD(PF_R|PF_W)`、PE `.data` 可写 + 真机重验）。

## 8. 落地记录（M3-288）：第 2 步（`str`）已完成

`error_payload_void.z` 翻掉，语料 **36/57 → 37/57**。

### 8.1 改法

| 处 | 改动 |
|---|---|
| 载荷种类 | `fe_err_payload_kind()` 增 `str` = **3** |
| 抛点 | `str` 载荷不再走 `fe_expr`（标量求值），改走 **`fe_str_expr`**（字符串字面量 / 字符串值变量 / 返回 `str` 的调用，与 `io.print`、`@len`、`return` 同一份判据）物化到两格 → `mov r11,[ptr 槽]`、`mov r10,[len 槽]`，`edx = tag`、`eax = 0` |
| 接错点 ×4 | `catch |e|` 的绑定槽 2 → **3**（tag / payload / len），多存一条 `mov [len 槽],r10` |
| 重抛 | `return e;` 补一条 `mov r10,[绑定 len 槽]`，否则外层拿到的 len 是垃圾（打印长度就是错的） |
| `match` 主语 | 临时槽 2 → **3**，ERRV 主语把 len 一起搬 |
| arm 绑定 | `str` 载荷的 `.variant(bind)` 占 **两槽**、`VKIND = FE_VK_STRLIT` —— 这样 `io.print(m)` / `@len(m)` 直接可用 |

### 8.2 **最重要的一条教训：这个文件里的"文本替换"会留下孤儿操作数**

`std/selfexpr.z` 的机器码是**逐字节手写**的（`*(code + c) = 0x48; …`）。上一轮我把
`mov rax,rdx; shr rax,32; movsxd rax,eax` 换成 `mov rax,r11` 时，替换串只覆盖到
**`shr` 的 0x48 前缀行**，后面三行操作数（`0xc1 / 0xe8 / 32`）和 `movsxd` 留在原地 ——
于是产物里多出 4 个字节，把后续指令流**整体错位**。

- 后果：`catch` 的载荷槽被写成垃圾；`error_payload` 这类标量载荷用例直接变成 0。
- **为什么门禁没抓到上一轮**：这两处属于「可失败**结构体**返回 + catch」与「可失败**枚举**返回
  + catch」，语料与当时的探针都没走这两条路；标量探针（`minpay`）也发现不了。
- **怎么定位的**：把 ELF 的代码段 `dd` 出来（`skip=120`）再 `objdump -D -b binary -m i386:x86-64`，
  一眼看到 `mov rax,[payload]` 之后紧跟着 `mov rax,[len]`，而 payload 的**存储**在那之后 —— 顺序反了。
- **纪律**：改这种手写字节的序列，替换串必须覆盖**完整指令**（含所有操作数行），
  并且**必须**有能走到那条路径的探针。门禁 99 现在把这两条布局钉住了。
