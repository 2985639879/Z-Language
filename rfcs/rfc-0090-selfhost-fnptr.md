# RFC-0090：自举后端的函数值最小切片（`fn (…) -> T`）

- 状态：**已接受**（方案已定；实现待进行 —— 本文是施工图，不是完成报告）
- 相关：RFC-0085（自举总纲）、RFC-0089（阶段 2）、`docs/self-hosting.md`

## 1. 为什么需要这份 RFC

`std/selfexpr.z` 目前对 `fn (…) -> T` **整体具名拒绝**（E0901），语料里受影响的至少有
`tests/cases/fnptr_return.z` 与 `std/{fastcgi,http2,iocp}.z` 的 handler 字段。
一次性做全（形参 / 字段 / 返回值 / 局部 / 数组元素）风险过大，所以本 RFC 把
**最小可验证切片**固定下来，并明确"这个切片之外一律具名拒绝"。

## 2. 语言面（以 `docs/m1-language.md` 为准）

- 类型写作 `fn (T1, T2) -> R`（`docs/m1-language.md` §3 类型表、§10.6）。
  `language-spec/Z-Language-Spec-v8.0.md` 本身**没有**函数类型产生式；规范侧只承认
  §4.4 的 `dyn Interface` 间接调用。因此这是**实现子集**，不是规范强制项。
- 值只来自**顶层具名函数**（无闭包、无捕获、无方法值）。

## 3. 参考实现的可观察行为（实测，作为判据）

```z
module main;
import std.io;
fn dbl(x: i32) -> i32 { return x * 2; }
fn apply(f: fn (i32) -> i32, x: i32) -> i32 { return f(x); }
fn main() -> i32 { io.print_int(apply(dbl, 21) as i64); io.println(""); return 0; }
```

`./zig-out/bin/z build … && ./x` → `42`。生成的 C 是 `int32_t (*f)(int32_t)`，
反汇编 `z_apply` = `mov %rdi,%rax; mov %esi,%edi; pop %rbp; jmp *%rax` ——
**一个 8 字节字走普通实参寄存器**，间接转移一条指令。

## 4. 最小切片（只做这些）

1. **类型位置**：仅 `fn (i32) -> i32`，且**仅作函数形参类型**。
   一个寄存器、普通标量 ABI、无 sret、无错误通道、无 `str`。
2. **值位置**：顶层具名函数**仅可作为** fnptr 形参的实参；被指向的函数必须同样是
   `fn (x: i32) -> i32`、不可失败、非 `void`/`str`/结构体，且**已登记**（只支持后向引用）。
3. **调用位置**：fnptr 形参**只能按自己的名字直接调用**，参数**恰好 1 个**；结果在 rax。
   允许把 fnptr 形参原样转交给另一个 fnptr 形参（`apply(f, 1)`）。
4. **交付判据**：`apply(dbl, 21)` → `42`，与参考逐字节一致；
   `tests/cases/fnptr_return.z` **保持拒绝**（它需要 `-> fn …` 与结构体字段），
   所以差分门禁的计数不变。

## 5. 施工图（全部在 `std/selfexpr.z`，**零 ctx 布局改动**）

关键发现：**不需要新增 ctx 表**。代码地址可以复用既有的 32 位 rip 相对补丁表 ——
补丁表当前存的偏移都 < 8192，所以用 `1 << 40` 作哨兵编码"函数下标"是无歧义的。

| # | 改动 | 位置（按函数名定位，行号会漂） | 规模 | 风险 |
|---|---|---|---|---|
| 1 | 代码地址物化：发 `48 8D 05 disp32`（`lea rax,[rip+…]`，site = c+3，与数据段 `lea` 几何相同）；最终补丁循环里判 `doff >= FE_PATCH_FN_MARK` ⇒ `target = f_start[doff - MARK]`，否则 `code_len + doff` | `compile_fn_core` 的补丁回填循环；新增 `FE_PATCH_FN_MARK` 常量 + 一个 helper | ~20 行 | **安全** |
| 2 | 形参类型接受：把 `fn (…) -> …` 的形状匹配器写出来（必须整体吃掉 `(…) -> T`；现有"跳到 `,`/`)`"的实现会停在内层 `)` 上） | 形参扫描（`fe_ctx_scan` 的形参循环） | ~45 行 + 15 | 中 |
| 3 | 间接调用：被调方是**本函数 fnptr 形参**时，`mov rax,[rbp-8*(slot+1)]` + `FF D0`，并**跳过** `cs/cto/ctl/nc` 记录与 `FE_CTX_CALLSRET` 审计格 | 唯一的用户调用发射点（现状只此一处 `e8`） | ~35 行 | 安全 |
| 4 | 实参分派：被调方第 k 个形参是 fnptr 且实参是裸标识符 ⇒ ① 顶层函数名 → `lea` + 补丁条目（校验签名）；② 本函数的 fnptr 形参 → 传它的槽值 | 实参循环（复用 REF/HPTR/struct 的既有分派套路）+ `fe_fn_param_is_fnptr` helper | ~40 + 35 行 | 中 |
| 5 | **修 `fe_fn_param_is_str` 的形参走查器**（它按朴素"跳到 `,`"前进）：`fn g(f: fn (i32)->i32, s: str)` 会让它判 `s` 不是 str ⇒ 调用方传 1 个寄存器、callee 读 2 个 = **静默 ABI 错位** | 该 helper 的参数走查循环 | ~10 行 | **最高风险，必须先行修** |
| 6 | 其余位置的具名拒绝：结构体字段、`let/var` 标注、返回类型（已具名）、`[]fn`/`?fn`/`*fn`/`&fn`、把 fnptr 当标量（`f as i64` 参考是 E0202） | 对应位置各一处 `fe_diag(… "E0901" …)` | ~40 行 | 必须 |
| 7 | PE 模式（`.exe`）：函数值/间接调用一律先拒绝，直到验证过 | `selfpe` 分支 | ~8 行 | 建议 |

## 6. 必须保持的拒绝清单（全部具名 E0901）

- `fn (…)` 出现在形参以外任何类型位置；
- 任何非 `fn (i32) -> i32` 的签名（0/2+ 参数、`-> void`、`-> str`、`-> S`、可失败、`&T`）；
- 函数名出现在 fnptr 实参以外的值位置（`let g = dbl;` / `return dbl;` / 结构体字面量字段 / 数组元素）——
  **这一条今天已经实现**（按源码扫 `fn NAME(`，前后向都点名），本切片不得让它退化成未具名；
- fnptr 形参当标量用（`f as i64` / `f + 1` / `print_int(f)` / `f == g`）；
- 前向引用（被指向的函数在调用点之后定义）；
- 间接调用参数 ≠ 1、以及间接调用任何**不是**本函数 fnptr 形参的东西；
- 闭包、匿名 `fn (…) { … }` 值、方法值、fnptr 数组/字段、泛型位置的 `fn`；
- PE 模式（在验证前）。

## 7. 门禁与回归

新增门禁（`tests/selfhost/run.sh`）：
1. `apply(dbl, 21)` → `42`，与参考 stdout/rc 逐字节一致；
2. `tests/cases/fnptr_return.z` **仍然**是具名 E0901 且**不产出二进制**；
3. 第 6 节每一条拒绝各一条断言（编出来 = FAIL / 有二进制 = FAIL / 没 E0901 = FAIL）；
4. `str` 在 fnptr 形参**之后**的用例（第 5 项那个静默 ABI 陷阱的回归钉子）。

必跑回归：

```bash
export PATH=/home/ZLanguage/.toolchain/bin:$PATH
df -h /                       # 磁盘 >90% 会静默破坏 zig cache（踩过）
zig build test
bash tests/run.sh
bash tests/selfhost/run.sh    # 含 452 格溢出矩阵
bash tools/ccself_diff.sh --quiet --backend ./zig-out/bin/zself   # differs 0 / refused-unnamed 0
Z_SELF_BACKEND=./zig-out/bin/zself bash tools/ccself_report.sh     # 32/57 不得下降
bash tools/fmt_check.sh && bash tools/lint_gate.sh && bash tools/docs_check.sh
./z test std
```

## 8. 现在的状态（诚实）

- 该切片**尚未实现**。`fn (…)` 各位置仍整体具名拒绝；`let g = dbl;` 已具名拒绝（M3-233）。
- 第 5 项的静默 ABI 陷阱**当前不存在**，因为 fnptr 形参还被拒绝 —— 一旦开始接受
  fnptr 形参，它就会变成真 bug，所以施工顺序是 **5 → 1 → 2 → 3 → 4 → 6 → 7**。

## 9. 进度记录（施工实况，勿删）

| 步骤 | 状态 | 说明 |
|---|---|---|
| 5 形参走查器括号配平 | ✅ M3-257 | 先做了这条（RFC 标的"最高风险、必须先行"） |
| 1 代码地址哨兵 | ✅ M3-263 | `PATCH_DATA >= 1<<40` ⇒ 目标 = `f_start[i]`；回填公式与数据段 lea 同一套，零 ctx 布局改动 |
| 2 形参类型接受 | ⏳ **两次尝试、两次回退** | 需要在**两处**放行：预扫描 `fe_unsupported_at` 的 `fn (` 规则 + 形参扫描。只放宽预扫描后编译能过预扫描，但形参扫描里的 `continue_ok` 分支把帧槽吃光（`FE_MAX_SLOTS` 用尽）—— 说明形参循环的推进/槽分配被改乱了。**回退到 `d2f81ca`（绿树）**，不要带着半成品往下走。 |
| 3 `call rax` 间接调用 | 未开始 | 调用点：`IDENT (` 且 `IDENT` 是本地符号、`VKIND == FE_VK_FNPTR`（常量 246，已在本次尝试中引入后回退） |
| 4 实参 = 顶层函数名 | 未开始 | 需要 `fe_fn_param_is_fnptr(ctx, src, off, len, k)`（照抄 `fe_fn_param_is_str` 的形状），命中后发 `lea rax,[rip+disp32]` + 哨兵登记 |
| 6/7 拒绝清单 / PE | 部分已有 | 函数名当值、`let f: fn…`、结构体字段 fn 型今天都已具名拒绝（M3-262 探针确认） |

**下次开工的正确切入点**：先把步骤 2 做**干净**——在形参扫描里只加"识别 + 放行 + `sym_arr = FE_VK_FNPTR`"三件事，
**不要**引入 `continue_ok` 这种跨分支标志（它会把外层循环的推进条件改乱）；然后在同一轮里立刻用
`fn apply(f: fn (i32) -> i32, x: i32) -> i32` 做冒烟，确认帧槽数正常（`FE_MAX_SLOTS` 远未用尽）。

### 第二次尝试（M3-265）得到的**关键结论**（下次别再踩）

第一次失败被归因于我加的 `continue_ok` 跨分支标志。第二次**去掉那个标志**、把"fn 形参"写成与邻居
完全同构的独立分支（识别 → 登记 → 跳过剩余类型文本 → `continue`）之后，问题**依然存在**：
`fn apply(f: fn (i32) -> i32) -> i32 { return 0; }` 一编译就报 `FE_MAX_SLOTS` 用尽，
而**不带 fn 形参的同形函数完全正常**（对照实验：`fn add(a: i32, b: i32)` 通过）。

所以真正的坑不是标志，而是：**我用 `sym_arr[nsym-1] = FE_VK_FNPTR(246)` 给形参打标记**。
序言里 `sym_arr` 的取值被当作**结构体池下标**来解释（`psi` / `arrv` 两条分支），
于是 246 落进 `*(ctx + FE_CTX_ST_NF + 245)` 这种越界读，读到一个巨大的"字段数"，
按它 `cg_slot_take` ⇒ 帧槽瞬间用尽。**`sym_arr` 不是"任意 VKIND"容器**。

**下次的正确做法（两条二选一，都别碰 `sym_arr`）**：
1. 只把"这个形参是 fn 型"记在 `FE_CTX_SW`（每符号宽度码，序言里对非整数码视为"不检查"）——
   用一个专用码（如 200）；或
2. 干脆**不记**：调用点用"扫被调方形参表源码"的探针（仿 `fe_fn_param_is_str`）判断第 k 个形参是不是
   `fn (i32) -> i32`，本地符号一侧则在 `IDENT (` 处扫**本函数**形参表。两条都保持 ctx 布局不变。

另外：`fe_unsupported_at` 的 `fn (` 规则必须先放宽（只放行恰好 `fn (i32) -> i32`），否则连预扫描都过不去；
这一步在第二次尝试里已经验证可用（放宽后错误信息从"fn 泛型或函数指针形状"变成了真正的槽预算报错）。

### 第三次尝试（M3-266）：形参类型**能编了**，但**制造了一个未具名拒绝** → 再回退

值得记下来的正面结果：把标记改到 `FE_CTX_SW = 200`（而不是 `sym_arr`）之后，
`fn apply(f: fn (i32) -> i32) -> i32 { return 0; }` **不再爆帧槽、能编出来**了
（对照：`fn add(a: i32, b: i32)` 一直正常）。所以 `sym_arr` 那条结论是对的，`SW` 是可用的标记位。

**但同一轮里冒出一个更严重的问题**：`tests/cases/fnptr_return.z` 从"具名拒绝"变成了
**未具名拒绝**（`calc: no output produced`）——门禁 76 的差分当场报 `differs 1 / 1 unnamed`。
原因：预扫描放行了"恰好 `fn (i32) -> i32`"之后，这个用例越过了原来的具名闸门，
而它真正需要的东西（返回 `fn …` / 结构体字段 fn 型）这一轮**没实现**，于是走到某处静默失败。

**结论（下次必须遵守的顺序）**：预扫描的放宽**不能单独上线**。要么
1. 放宽 + 调用路径（步骤 3/4）**同一次提交**，一起把 `fnptr_return` 落回具名拒绝；要么
2. 预扫描**不**放宽，改为在形参解析点内部就地跳过（预扫描仍按"含 `fn (…)` 就拒绝"处理）——
   但这样形参解析点根本到不了，所以实际只能是方案 1。

已回退到 `e90cfb2`（语料 33/57、`differs 0`、`unnamed 0`、selfhost 170/170）。

## 10. 下一块：`-> fn (i32) -> i32` 返回类型 + 结构体 fn 字段（把 `fnptr_return.z` 翻掉）

最小切片（M3-267）已交付：形参 + 顶层函数名实参 + `call rax`。`tests/cases/fnptr_return.z`
还需要三样，缺一不可（所以单独实现其中一样**不会**改变语料计数）：

1. **`fn pick(flag: bool) -> fn (i32) -> i32`** —— 返回代码地址。
   * 预扫描：`fn (…)` 目前只在**形参表内**放行（`fe_in_param_list`）→ 还要允许 `-> fn (i32) -> i32`。
   * 签名扫描：跳过该类型文本，`ret_ty` 保持 `usize_max()`（它就是标量 rax），
     把返回宽度码 `FE_CTX_FN_W` 记成 **200**（`fe_ty_code` 永远不产生 200，无歧义）。
2. **`return dbl;` / `return inc;`** —— `return` 处把一个顶层函数名物化成地址。
   **已知阻塞点**：`return` 在 `fe_block` 里处理，那里**拿不到"当前函数"的下标**，
   所以读不到本函数的 `FE_CTX_FN_W`。两条出路：
   （a）加一个 ctx 槽记"当前函数下标"（要同时改**两条**布局自检链，风险中等但一次到位）；
   （b）`return` 处若表达式是**顶层函数名**且本函数返回类型是 `fn (…)`（需要 (a) 的信息），
       否则具名拒绝 —— 也就是说 (b) 依赖 (a)。**建议走 (a)**。
3. **`struct Ops { op: fn (i32) -> i32 }` + `Ops { op: inc }` + `ops.op(3)`** —— 字段里存代码地址：
   结构体字面量的字段值 = 顶层函数名 → `lea` + 哨兵补丁（与实参路径同一套）；
   字段调用 `ops.op(3)` → 读字段槽 → `call rax`（与 SW==200 的本地符号同一套发射）。
4. **`let f = pick(true);`** —— 被调方返回 fn 值时，把 `f` 的 `SW` 记成 200
   （调用点读 `FE_CTX_FN_W + 被调方下标 == 200` 即可，无需新表）。

**验收线**：`fnptr_return.z` 从具名拒绝变成**逐字节一致**（语料 33/57 → 34/57），
且 `differs 0 / refused-unnamed 0` 不变；切片外形状（`-> fn () -> i32`、`[]fn`、`?fn`、`*fn`）仍具名拒绝。
