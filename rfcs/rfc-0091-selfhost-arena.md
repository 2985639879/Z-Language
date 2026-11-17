# RFC-0091：自举后端的 `std.mem.Arena` 切片（把 `stdlib_api.z` 翻过来）

- 状态：**已接受**（方案已定；实现待进行 —— 本文是施工图，不是完成报告）
- 相关：RFC-0085（自举总纲）、RFC-0089（阶段 2）、RFC-0090（`fn (…) -> T` 切片）

## 1. 为什么是这块

`bash tools/ccself_gaps.sh` 把 25 个被拒语料分成 9 个桶，其中 `optional` 桶只有 1 例：
**`tests/cases/stdlib_api.z`**。它现在已经**只差 `std.mem.Arena` 这一节**：

| 用例里用到的 | 现状 |
|---|---|
| `std.sort` 数组切片排序 | ✅ 已通 |
| `std.text` 的 find / starts_with / ends_with / index_of / count_byte | ✅ 已通（含 `orelse` / `.?` 两种位置与 `find_from`） |
| `std.core` 的 min / max / clamp / abs | ✅ 已通 |
| `std.mem.Arena`（构造 + 5 个方法） | ❌ **本 RFC 要解决的唯一障碍** |
| `import` 条数（5 个） | ✅ 预算已提到 8（M3-240） |

所以这一块做完，语料覆盖 **32/57 → 33/57**，并且第一次证明"跨模块 class 的**固定面**投影"
这条路能走通（不实现 class 语义，只把 `std.mem` 的一个具体类型按固定 ABI 投影）。

## 2. 精确的语言面（只做这些）

`tests/cases/stdlib_api.z` 里出现的**全部**形状：

```z
var arena = mem.arena_init(64) catch |e| { …; return; };
arena.capacity()      // -> usize
arena.alloc(8) catch |e| { …; return; }   // -> !*u8（指针）
arena.used_bytes()    // -> usize
arena.reset()         // -> void
arena.deinit()        // -> void
```

**之外一律具名拒绝**（见 §6）。

## 3. 表示（关键决定）

`arena` 这个符号**就是一格**（标量），里面放**块指针**；块布局（24 字节头 + 数据区）：

| 偏移 | 内容 |
|---|---|
| `h+0` | `base` = 数据区首字节（`h+24`） |
| `h+8` | `cap` = 用户请求的容量 |
| `h+16` | `used` = 已用字节 |
| `h+24 …` | 数据区 |

`mem.arena_init(n)` 的发射（一次 `mmap`，与 `fe_mem_alloc` 同一条系统调用路径）：

1. 申请 `n + 24` 字节 → `rax` = 块指针（失败 → 错误通道，见 §4）；
2. `base = rax + 24`、`cap = n`、`used = 0` 三段写入；
3. 结果 `rax = 块指针`。

**为什么不用"块指针 + 两格符号"**：符号是三格就要求 `let/var` 路径按数组登记，
而 `arena.capacity()` 这类"符号.方法()"的识别又要另一套。一个指针 + 一个 24 字节头，
让**符号仍然是一格标量**，`let` / `var` / 传参 / 赋值全都零改动。

## 4. 错误通道（`catch`）

`mem.heap_alloc` 已经是"`rax` = 指针、`rdx` = 错误 tag"的两寄存器形状，`var p = mem.heap_alloc(n) catch |e| {…}`
这条路**现成可用**。`arena_init` 与 `arena.alloc` 按同一形状发射即可：

- `arena_init`：`mmap` 返回负值（`rax` 高位为 1 或 `rax > -4096`）→ 走 `fe_mem_alloc` 现成的判定；
- `arena.alloc(k)`：先算 `need = used + k`，**无符号比较** `need > cap` →
  溢出则 `rdx = 错误 tag`（与 `heap_alloc` 失败同一个 tag 值），否则
  `used = need`、`rax = base + (need - k)`、`rdx = 0`。

## 5. 施工图（全部在 `std/selfexpr.z`）

| # | 改动 | 位置 | 规模 | 风险 |
|---|---|---|---|---|
| 1 | 新 VKIND `FE_VK_ARENA = 247`（246/247 至今未用；`FE_VK_HPTR=248` 起上面已有 7 个）。**只加常量，不动 ctx 布局** | `FE_VK_*` 常量区 | 3 行 | 安全 |
| 2 | `fe_mem_kind` 增加 `arena_init`（kind 4）；`fe_mem_expr` 里 kind 4：解析 1 个实参 → 发 §3 的序列 | `fe_mem_kind` / `fe_mem_expr` | ~55 行 | 中 |
| 3 | `let/var` 绑定：`mem.arena_init(…)` 的返回值把 VKIND 记成 `FE_VK_ARENA`（`mem.heap_alloc` 记 `FE_VK_HPTR` 的同一处，照抄） | `let` 绑定的 `VKIND` 赋值点 | ~8 行 | 安全 |
| 4 | **方法调用识别**：表达式里遇到 `IDENT . NAME (` 且 `IDENT` 的 VKIND 是 `FE_VK_ARENA` → 按 NAME 分派 `capacity` / `used_bytes` / `alloc` / `reset` / `deinit`；其余 NAME 具名拒绝 | 字段访问解析处（`IDENT . NAME` 分支） | ~95 行 | 中 |
| 5 | `alloc` 的 `catch`：与 `heap_alloc` 同一形状（§4），**必须**先 `used+k` 无符号比较、再写 `used` —— 顺序错了就是静默越界 | 同上 | ~35 行 | **高** |
| 6 | 拒绝清单（§6）各一条 `fe_diag` | 各处 | ~30 行 | 必须 |
| 7 | PE 模式：`arena_init` 一律拒绝（`mmap` 是 Linux 系统调用；`VirtualAlloc` 未接） | §`FE_CTX_PE == 1` 分支 | ~6 行 | 必须 |

**合计约 230 行。零 ctx 布局改动**（只多一个 VKIND 常量），所以不需要动那两条布局自检链。

## 6. 必须保持的拒绝清单（全部具名 E0901）

- `mem.arena_init` / `arena.*` 的任何**其他**方法（`alloc_bytes`、`alloc_align`、`grow` …）；
- `arena` 当标量用（`arena as usize`、`print_int(arena)`、`arena == x`）；
- `arena` 出现在**另一函数的形参/返回值**（跨函数传句柄 = 传指针，本切片不做）；
- `arena` 被**重新赋值**（`arena = other`）或与其它 arena 比较；
- `arena.alloc(0)` 之外的零/负容量（`arena_init(0)` 参考实现的行为未验证 → 拒绝，不猜）；
- 结构体字段里存 arena、数组元素是 arena、`?arena`；
- **PE（`.exe`）模式**：`arena_init` 一律拒绝（`mmap`/`munmap` 是 Linux 裸系统调用，
  `VirtualAlloc`/`VirtualFree` 未接，也**绝不**把 Linux syscall 发进 `.exe`）。

## 7. 门禁（必须带）

1. `tests/cases/stdlib_api.z` 从"具名拒绝"变成"编译并逐字节一致" —— 这条要**同时**断言
   语料差分计数（`compiles 32/57` → `33/57`，门禁 42 的下限跟着抬）；
2. 一个独立探针：`arena_init(64)` + 三次 `alloc` + `used_bytes` 递增 + `reset` 归零 +
   `deinit` 后再 `alloc`（**期望错误**，不许静默成功）；
3. `alloc` 越界：`arena_init(8)` 后 `alloc(9)` → 必须走 `catch` 分支（打印失败行），
   且与参考**逐字节一致**；
4. §6 每条拒绝各一条断言（编出来 = FAIL / 有二进制 = FAIL / 没 E0901 = FAIL）；
5. PE 模式：`--target x86_64-windows-gnu` 下 `arena_init` 必须具名拒绝。

必跑回归：`zig build test`、`tests/run.sh`、`tests/selfhost/run.sh`（含 452 格矩阵）、
`tools/ccself_diff.sh`（`differs 0` / `refused-unnamed 0`）、`tools/ccself_report.sh`、
`tools/gate_selftest.sh`、`tools/perf_report.sh --check`、`fmt_check`/`lint_gate`/`docs_check`。

## 8. 现在的状态（诚实）

- `mem.arena_init` 与 `arena.*` **全部**仍是具名拒绝（"不在 std.mem 内置映射的固定面里"）。
- 这件事**不改**"全语言覆盖尚未达成"的结论：翻的是**一个**用例，
  剩下的 8 个桶（generics / match-value / dyn / float / fn-pointer / import-std-other /
  core-f64 / shared-class）与它无关。
- 施工顺序建议：**2 → 3 → 4 → 5 → 6 → 7 → 1**（VKIND 常量放最后加，避免中途半实现状态被误用）。
