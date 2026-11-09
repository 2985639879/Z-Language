# RFC-0056: comptime 编译期数据/代码生成（循环填充的查找表）

- 状态：**已实现（M3-39，2026-11-08）**
- 关联规范：§5.3（comptime 编译期代码生成）、§8.4（零开销常量表）
- 前置：RFC-0004（comptime 块）、RFC-0037（comptime 数组/查表）

## 1. 能力

comptime 块内的整数数组从「只能由字面量给出」扩展为**可在编译期用 `while` 循环逐个元素写入**，
因此可以在编译期生成任意大小的查找表/矩阵/多项式系数表，并直接落到 C 静态常数数组（零运行时开销）：

```z
const SQ: [8]i32 = comptime {
    var t = [0, 0, 0, 0, 0, 0, 0, 0];
    var i = 0;
    while (i < 8) {
        t[i] = i * i;
        i += 1;
    }
    t
};
```

也可以**用编译期纯标量函数驱动**（函数调用在 M3-20 已支持）：

```z
fn poly(x: i32) -> i32 { return 2 * x + 3; }

const VALS: [6]i32 = comptime {
    var t = [0, 0, 0, 0, 0, 0];
    var i = 0;
    while (i < 6) { t[i] = poly(i); i += 1; }
    t
};
```

## 2. 实现

- `CtValue.array` 由 `[]const i128` 改为 `[]i128`（arena 分配，编译期可变）。
- 新增 `ctEvalIndexAssign`：comptime 块内 `t[i] = v` 与复合赋值（`+=`/`-=` 等，复用 `ctArith`）；
  目标必须是**可变的**编译期数组本地变量；索引必须是整数常量，越界 → **E0512**「comptime array
  index out of bounds」；不可变本地（`let`）写入 → E0512。
- 生成结果仍经 `exprComptimeBlock` 的 `.array` 分支写入 `Program.comptime_values.array_items`，
  codegen 复用既有路径（顶层 const → `static const <ctype> zconst_x[N] = {...}`；局部 →
  compound literal），**不新增后端分支**。

## 3. 证据

- checker **412 passed**（+3：循环生成 `[4]i32` 表得 0/1/4/9；`poly(x)=2x+3` 驱动得 3/5/7；
  越界写入 → E0512）。
- e2e `tests/cases/comptime_codegen.z`：`const SQ: [8]i32` 编译期生成，运行时输出
  `0 1 4 9 16 25 36 49`（与 `.expected` 逐字节一致）。
- 负向 `E0512_comptime_array_assign_oob`（`t[9]` on `[4]i32`）与
  `E0512_comptime_array_assign_immutable`（`let t` 后写入）→ 均报 E0512。
- `sh tests/run.sh` → **41/41 正向 + 71/71 负向**。

## 4. 限制（M4）

- 元素类型仅整数（`i8..i64/u8..u64/usize/isize`），无 `f64`/`bool`/`str`/结构体数组；
- 数组长度上限 64（沿用 M3-22 的编译期数组上限）；
- 无编译期字符串拼接/生成 Z 源码的能力（`@typeName` 等只产生只读字符串常量）；
- 无 comptime 生成函数/类型（例如按表生成 `fn` 或 `struct`），不做模板实例化代码生成。

## 5. 门禁

- `zig build test` rc=0；run.sh **41/41 + 71/71**；`./z test std` 42；observability 21×3；
  testing 17/17；fmt **235 文件**；docs_check PASS；coverage gate PASS；code_size PASS；
  lint gate 48 文件 0 error/24 warning。
