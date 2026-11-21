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
