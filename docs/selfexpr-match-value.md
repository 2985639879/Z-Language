# `--cc=self`：`match` 作值的施工图（把 385 行语句级 match 抽成可复用函数）

> 目标：翻掉 `match-value` 桶里的 `errorsets.z`（语料 34/57 → 35/57），
> 且**不新增一条静默路径**。本文只写**已经核对过源码行号的事实**与改法，
> 不含猜测；下一轮按此机械执行，不需要重新调研。

## 1. 现状：拒绝点在哪儿、为什么当时拒

`std/selfexpr.z` 的 `fe_primary` 在表达式位置见到 `match` 时**具名拒绝**（E0901）：

```z
// std/selfexpr.z:18419 附近
if (kw_at(src, *pos, "match")) {
    fe_diag("selfexpr", "error[E0901]: `match` 作值（表达式位置）", src, *pos, 5,
        "：--cc=self 只支持把 `match` 当**语句**用；要拿值请在每个 arm 里 `return`，或先 `let` 绑定再在 arm 里赋值");
    *err = true;
    return c0;
}
```

拒绝理由是真实的结构性原因，不是懒：**`fe_primary` 的形参里没有块上下文**。
真实签名（`std/selfexpr.z`）：

```z
fn fe_primary(code, c0, src, pos, err, so, sl, ns,
              f_off, f_len, f_start, f_np, nf, cs, cto, ctl, nc, ctx) -> usize
```

对比 `fe_block` 多出来的五个参数：`depth`、`done`、`rj`、`nrj`、`data`。
语句级 `match` 编译时**必须**用 `depth + 1` 调 `fe_block`（见 §3），
而 `depth` 只存在于 `fe_block` 内部。所以"在 `fe_primary` 里直接编 match"要么
把五个参数穿过 `fe_expr` → `fe_primary` 的**几十个调用点**（机械但面很大），
要么给 ctx 添槽（改冻结布局）。

**两者都不必要**：`return match …` 与 `let v = match …` 都属于**语句层**，
那里 `depth/done/rj/nrj/data` 全都在手上。这是本施工图的关键判断。

## 2. 可复用的既有机制：结果槽 + `LASTK`

`if` 作值（`sign(x) = if (x > 0) { 1 } else { 0 }`）已经跑通，用的就是这套：

- `FE_CTX_TAILK`（[453]）：结果槽号；`FE_CTX_TAILD`：该槽属于哪一层的块。
- 块尾表达式写槽的通道：`FE_CTX_LASTK + depth` 的三态契约
  （`std/selfexpr.z:11811` / `:12045` / `:16678`）：
  - `0` = 该块既没 `return` 也没尾值（**值不完整 ⇒ 必须具名拒绝**）—— 块入口清零于 `:11811`；
  - `1` = 该块最后一条语句带走控制流（`return`）—— 置位于 `:12045`；
  - `2` = 该块以尾表达式交出值，且值已写进 `TAILK` 槽 —— 置位于 `:16678`。
- `if` 作值的分支块就是这么设的（`:13909`）：
  ```z
  *(ctx + FE_CTX_TAILK) = rslot;
  *(ctx + FE_CTX_TAILD) = depth + 1;
  c = fe_block(..., depth + 1, ...);
  ```
  编完检查 `*(ctx + FE_CTX_LASTK + depth + 1) == 0` ⇒ 具名拒绝（`:13918` / `:13965`）。

⇒ `match` 作值不需要发明新机制，只需要**把每个 arm 块也设成"尾值写槽"**。

## 3. 语句级 `match` 的位置与结构（实测行号）

- 入口：`fe_block` 语句循环里 `if (kw_at(src, *pos, "match"))`，**第 12826 行**。
- 结束：**第 13207 行**的右花括号；分支体最后一条语句是 **13206 行的 `continue;`**
  （`for` 分支从 13209 行开始）。分支体合计 **约 380 行**。
- 内部结构（顺序）：
  1. `*pos += 5`；`tslot = cg_slot_take(ctx, 2)`（tag 槽 + payload 槽，`FE_MAX_SLOTS` 预算越界时 `*err`）。
  2. 主语取值三形态：纯变量（`fe_subject_var`，枚举/错误值两槽，标量一槽打包字）、
     调用结果（`fe_subject_call_kind` 判返回形态，`sck >= 2` 具名拒绝）、其它表达式。
  3. 逐个 arm：模式（前导点 `.variant` / `.variant(绑定)` / `Enum.variant` / 整数与负字面量 / `else`），
     解析用**已有的**辅助：`fe_variant_index`、`fe_err_tag_here`、`fe_ctx_find_struct`、
     `fe_ctx_find_field`；错误变体的载荷位图在 `FE_CTX_E_PM`。
  4. **arm 块编译点在第 13148 行**：
     ```z
     c = fe_block(code, c, src, pos, err, so, sl, ns, f_off, f_len, f_start, f_np, nf,
         cs, cto, ctl, nc, depth + 1, done, rj, nrj, data, ctx);
     ```
     —— 就是这里要按 `vslot` 决定是否先设 `TAILK/TAILD`。
  5. arm 之间用 `jmp` 跳汇合（`jend[]`，最多 16 条；回填在 13182-13187 行）。
  6. 终止性推导（13188-13205）：全部 arm 以 `return` 收尾且覆盖全部 tag 时置
     `LASTK[depth] = 1`。**这段逻辑保持原样**，值位置另加自己的收尾。

## 4. 改法（四步，每步都可单独编译+跑门禁）

### 步骤 1：机械抽取（零行为变化）

签名（与 `fe_block` 同参，末尾多一个结果槽）：

```z
fn fe_match_stmt(code: *mut u8, c0: usize, src: str, pos: *mut usize, err: *mut bool,
                 so: *mut usize, sl: *mut usize, ns: *mut usize,
                 f_off: usize, f_len: usize, f_start: usize, f_np: usize, nf: usize,
                 cs: usize, cto: usize, ctl: usize, nc: usize,
                 depth: usize, done: usize, rj: usize, nrj: usize, data: usize,
                 ctx: *mut usize, vslot: usize) -> usize
```

- 把 12826–13207 整段（分支体 12827–13205 + 13206 行 `continue;`）搬进函数体；
  **唯一必须改的一处**：13206 行的 `continue;` → `return c;`。
  （`continue` 是语句循环的语义；搬出后由调用点的 `continue` 承担。）
- `fe_block` 里原处变成：

  ```z
  if (kw_at(src, *pos, "match")) {
      c = fe_match_stmt(code, c, src, pos, err, so, sl, ns, f_off, f_len, f_start, f_np, nf,
          cs, cto, ctl, nc, depth, done, rj, nrj, data, ctx, usize_max());
      if (*err) {
          return c;
      }
      continue;
  }
  ```

  `vslot == usize_max()` 表示**语句语义**（arm 的值丢弃，与今天完全一致）。
- 验收：`zig build`；`tests/selfhost/run.sh` 仍 **177/177**；`ccself_report` 仍 **34/57**。
  这一步**不许有任何行为变化**——这是能把后面三步的风险压到最小的前提。

### 步骤 2：`vslot` 打开"尾值写槽"

在 13148 行那个 `fe_block` 调用前后加（仅 `vslot != usize_max()` 时）：

```z
if (vslot != usize_max()) {
    *(ctx + FE_CTX_TAILK) = vslot;
    *(ctx + FE_CTX_TAILD) = depth + 1;
}
c = fe_block(..., depth + 1, ...);
if (*err) { return c; }
if (vslot != usize_max()) {
    let lk = *(ctx + FE_CTX_LASTK + depth + 1);
    if (lk == 0) { *err = true; return c; }   // 见步骤 4：换成具名诊断
}
```

`lk == 1`（arm 以 `return` 收尾）合法：那条路径不会执行 match 之后的读槽。
`lk == 2`（尾值已写槽）合法。

### 步骤 3：两个语句层入口

1. **`return` 语句**（`errorsets.z` 用的就是它）：
   `return` 之后若 `kw_at(src, *pos, "match")` →

   ```z
   let vslot = cg_slot_take(ctx, 1);
   if (vslot == usize_max()) { /* 具名拒绝：槽预算越界 */ }
   c = fe_match_stmt(..., depth, done, rj, nrj, data, ctx, vslot);
   if (*err) { return c; }
   c = cg_ld_q(code, c, vslot);   // mov rax,[rbp-vslot]
   // 之后走原有的 return 发射（含 LASTK[depth] = 1）
   ```

2. **`let` / `var` 的右值**同形：编完 `cg_ld_q` 后接原有的"存进变量槽"路径。
   这样 `let v = match x { … };` 也不需要 `fe_primary` 参与。

### 步骤 4：边界探针（与功能同批落地，缺一不可）

新能力必须自带"说得出原因"的边界，逐条加进 `tests/selfhost/run.sh` 的 ccself 块：

| 探针（最小 Z 程序） | 期望 |
|---|---|
| `return match err { .a => { 1 } .b => { 2 } };` | **编出**且与参考 stdout/退出码一致 |
| `let v = match x { 0 => { 7 } else => { 9 } };` | **编出**且一致 |
| arm 块里没有任何尾值/return（`{ let q = 1; }`） | **具名** E0901（值不完整），零二进制 |
| 嵌套值位置 `io.print_int(match x { … } as i64)`（`fe_primary` 那条路） | **具名** E0901（本轮不支持），零二进制 |
| arm 块里 `break`（无外层循环） | **具名**（沿用 `break` 在循环外的既有拒绝） |
| `match` 作值但**不穷尽**（无 `else`、非穷尽枚举） | **具名**（沿用语句级 match 的穷尽性拒绝） |

## 5. 为什么不做"另一条捷径"

- **在 `fe_primary` 里再写一份模式匹配**：会出现第二套模式语义，两套迟早不同步
  —— 正是本仓库反复抓到的静默类缺陷来源。抽取 + 复用是唯一自洽的做法。
- **给 ctx 加 `depth/done/rj/nrj/data` 槽**：能避开抽取，但改的是"冻结式"的
  ctx 布局（`FE_CTX_*` 常量 + 3732-3734 行的静态断言），收益不抵风险。
- **放宽 `fe_primary` 的拒绝让源码落到通用路径**：会让"具名拒绝"退化成沉默
  —— M3-264 / M3-266 / M3-276 三次实测都证明这条路会把具名拒绝换成沉默，
  全部被门禁当场抓住并回退。**禁止**。

## 6. 下一块（不在本切片）

`error-payload` 的 3 例（`u64` / `str` / `struct Code` 载荷）卡在同一条 ABI 事实：
错误通道是 `rdx = (载荷 << 32) | tag`，载荷只剩高 32 位。可能需要第二条通道
（`r8`/`r9` 或"载荷指针 + 运行时对象"），要动**所有**错误传播点，风险高于本切片，
所以排在 `match` 作值之后。

## 7. 落地记录（M3-288）：实际改法比本施工图更小

写这份施工图时我判断"要把 12826–13207 那 380 行搬成 `fe_match_stmt(vslot)`"。真正动手时
发现了一条更小的路，**已按更小的那条落地**，这里如实记下差异，免得后面的人照着 §1–§4 去搬那 380 行。

### 7.1 关键观察：`return` 与 `match` 在同一条语句循环里

`fe_block` 是个普通函数，`return` 分支和 `match` 分支都在它的 `while (not *err)` 语句循环里。
所以"`return` 看到 `match` 之后，把 `match` 交给 match 分支去编、编完再回到返回收尾"这件事，
**只需要一个本块的局部变量**就能传递，不需要把 380 行搬出函数，也不需要 ctx 加槽
（`FE_CTX_INTRY` 当年就是为同类问题动了布局表的空隙，这里连这点代价都省了）。

### 7.2 实际改动（`std/selfexpr.z`，净 +140 行左右）

1. **两个共享小函数**
   - `fe_emit_ret_value(...)`：值已在 rax 时的统一收尾（可失败函数 `xor edx,edx` + 登记 `jmp 尾声`
     的回填点）。原来这段在通用 `return <expr>` 路径里，现在**两处共用**（`return <值>` 与
     `return match …`），杜绝"两份收尾先过期一份"。
   - `fe_match_miss_trap(...)`：未命中陷阱（ELF 走 `cg_panic_seq`，PE 走 `ExitProcess(134)`）。
2. **`fe_block` 两个局部变量**：`mvslot`（待补的 match 结果槽，`usize_max()` = 无）、
   `mvbase`（取槽前的槽水位，match 结束后回退）。
3. **`return` 分支**：`return` 之后若紧跟 `match` → 取一个槽、**先清零**、记进 `mvslot`、
   `continue` 把 `match` 交给 match 分支。拒绝：str / 结构体 / 枚举返回类型（具名 E0901）。
4. **match 语句分支**：`mvslot` 有效时，每个 arm 块前设 `TAILK/TAILD`（与 `if` 作值同一套通道）、
   块后按 `LASTK` 判"arm 有没有交出值"（0 ⇒ 具名拒绝）；末尾读槽 → `fe_emit_ret_value` →
   本块置 `LASTK = 1`（`catch |e| { return match e { … }; }` 的 handler 靠它确认收尾）→ 回退槽水位。
5. **语句分号**：`match` 是 block-like 语句（不吃 `;`），但 `return match … ;` 的 `;` 必须由这里吃掉
   —— 语句循环**没有**"空语句"分支，漏吃就是静默 `*err`（不是具名拒绝）。这是落地时抓到的第一个坑。

### 7.3 与参考实现对齐的两条实测事实（不是猜）

| 事实 | 怎么测出来的 | 对实现的约束 |
|---|---|---|
| **未命中交出 0**（确定性，不是脏栈巧合） | `return match x { 0=>{1000} 1=>{2000} }` 传 7，先把栈弄脏（`dirty(1234)` 写多个局部）再跑，参考仍打印 `0` | 结果槽**先清零**；这一段**不能**用 panic 兜底，否则与参考行为不一致 |
| **错误集不穷尽会被前端拦住** | `error E1 { a b }` 只列 `.a` → 前端报 `E0608 ... missing error(s) b` | 错误值主语 + 无 `else` ⇒ 未命中路径**不可达**，陷阱只作"前端没拦住就响亮地死"的兜底 |

所以陷阱只收"错误值主语 + 无 else"这一格；标量主语 + 无 else 走"清零 = 与参考同形"。

### 7.4 落地后的门禁（真跑数字）

- `tools/ccself_report.sh`：**compiles 35/57, identical 35/57**（原 34）。
- `tools/ccself_diff.sh`：**identical 87, differs 0, refused 22, refused-unnamed 0**（原 83/0/26/0）。
- `tests/selfhost/run.sh` 第 97 块：4 条正向（标量+else / 错误集穷尽 / 可失败 `!T` / 非穷尽标量）
  与参考**逐字节 + 退出码**一致；3 条反向（`let v = match …;`、str 返回、arm 不交值）
  必须**具名 E0901 且不产二进制**。
- `tests/selfhost/ccself_floor.txt` 两个下限一起抬到 **35**。

### 7.5 仍然不支持（具名拒绝，不是沉默）

- `let v = match …;`、`io.print_int(match …)` 等**嵌套值位置**（`fe_primary` 那条路，具名 E0901）。
- str / 结构体 / 枚举返回类型的 `return match`。
- 若哪天要支持上面两条，正确做法仍是"把值落到槽里再取"，而不是在 `fe_primary` 里再写一套模式匹配。
