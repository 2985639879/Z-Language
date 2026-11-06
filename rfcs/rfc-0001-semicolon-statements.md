# RFC-0001: 语句分隔符改为显式分号 `;`

- 状态：**已接受**（规范所有者直接要求，2026-11-06）
- 变更类型：**语法级不兼容变更**（规范 §20.1 必须 RFC；§3.1.1 一致性）
- 影响版本：Z M1.1（edition `z2026`）；所有 `.z` 源码、`z fmt`、示例、测试、文档

## 背景

v8.0 规范的示例代码采用**换行终止语句**（newline-terminated，类似 Zig/Go 风格）：
语句之间没有分隔符，换行即语句结束。M1 已按此实现（parser 的 `nl_sig` 机制）。

规范所有者在验收时明确要求：**代码后面应该有 `;` 分隔符**。理由（据规范原则推导）：

1. §3.1.1 一致性：分号让"语句结束"在**词法层可见**，不依赖换行/缩进等排版信息；
2. §3.1.2 可预测性：一行内多语句、跨行表达式不再有歧义，也不存在自动分号插入（ASI）类陷阱；
3. 与 C 系语言（含 Zig/C/Rust 表达式语句）的直觉一致，降低新成员阅读成本；
4. 格式化器 `z fmt` 的换行决策与"语句边界"解耦：换行纯排版，语句边界由 `;` 唯一决定。

## 语法定义（M1.1）

### 必须以 `;` 结尾

| 结构 | 示例 |
|---|---|
| `let` / `var` 声明 | `let x: i32 = 1;` |
| 表达式语句（非 block-like） | `io.println("hi");` |
| 赋值 / 复合赋值 | `x = x + 1;` / `s += 2;` |
| `return`（有/无返回值） | `return value;` / `return;` |
| `break` / `continue` | `break;` / `continue;` |
| `defer` 表达式形式 | `defer arena.deinit();` |
| 模块声明 | `module main;` |
| import | `import std.io;` / `import std.text as txt;` |
| 顶层 `const` | `const MAX: usize = 1024;` |
| 无函数体的 `fn`（`extern` / interface 方法签名） | `extern fn strlen(s: str) -> usize;` |

### 可省略 `;`（block-like 语句）

`if` / `while` / `for` / `match` / 裸块 `{ ... }` / `unsafe { ... }` /
`try { ... }` / `defer { ... }` 作为**语句**时以 `}` 结束，不需要 `;`。
解析器接受其后可选的 `;`（空语句），`z fmt` 会移除它以保持唯一写法。

```z
if (x > 0) {
    io.println("positive");
} else {
    io.println("non-positive");
}
while (i < n) {
    i = i + 1;
}
for item in items {
    io.println(item.text);
}
match op {
    .add => { return a + b; }
    .number(n) => { return n; }
    else => { return 0; }
}
```

### 块的值（tail expression）

块的值 = 块内**最后一个不以 `;` 结尾的表达式语句**；带 `;` 的是普通语句，
值被丢弃。因此：

```z
fn sign(x: i32) -> i32 {
    if (x > 0) {
        1          // tail expression（无 `;`）
    } else if (x < 0) {
        -1
    } else {
        0
    }
}
```

block-like 表达式（`if`/`match`/`try {}`/`unsafe {}`/`{}`）作为最后一项时同样可作为 tail。

### 逗号（成员与列表，保持不变）

结构体字段、枚举变体、`interface`/`impl` 方法列表、`match` 分支、参数列表、
调用实参、struct init 字段、数组字面量：**逗号分隔**（尾逗号允许）。
字段与枚举变体也允许用换行分隔（规范 §5.2 示例风格）。`z fmt` 统一为
"字段/变体一行一个、无尾逗号"（短 struct init 单行逗号分隔）。

### 换行

换行在 `()`、`[]`、`<>`、`{}` 内均为**纯 trivia**（不终止语句，不产生分号）；
行尾 `//` 注释结束于换行。**Z 不做自动分号插入（ASI）**。

## 兼容性

- 旧写法（换行终止语句）在 M1.1 **不再合法**：缺 `;` 报 `E0104 expected ';' after statement`，
  并在 note 中提示"Z 语句必须以 `;` 结尾"。
- 迁移工具：本仓库内所有 `.z` 与内嵌测试片段在同一 PR 内迁移；不提供自动迁移器
  （M2 的 `z fix` 将覆盖，见 ROADMAP）。
- edition 标记不变（`z2026`）；M1.1 是同一 edition 内的预发布修正，随 PR 提交
  CHANGELOG 与 ADR-0004。

## 实施清单

1. parser：`finishStatement` 要求 `;`；block-like 语句可选 `;`；更新错误恢复同步集
   （`;` / `}` / EOF）；`module`/`import`/`const`/无体 `fn` 要求 `;`。
2. 语义检查器：无变化（AST 不变）。
3. codegen：无变化（AST 不变）。
4. `z fmt`：保留并输出 `;`，删除"丢弃分号"与换行终止逻辑；保证幂等。
5. 迁移：`std/`、`examples/`、`tests/`、`benchmarks/`、编译器内嵌测试片段、文档代码块。
6. 负向测试：新增"缺分号 → E0104"用例；`tests/run.sh` 覆盖。
7. 文档：`docs/m1-language.md`、README、交付报告同步；ADR-0004 记录决策。

## 替代方案与取舍

| 方案 | 取舍 |
|---|---|
| 保持换行终止 | 被所有者否决；与"显式语法"目标不一致 |
| 分号可选（ASI） | 拒绝：违反 §3.1.1 一致性，且在 `return`/块尾处产生歧义 |
| Rust 式（`;` 区分语句/表达式） | 采纳；块尾规则与 Rust 相同，与现有 AST 兼容 |
