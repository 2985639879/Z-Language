# RFC-0004: comptime 块表达式（最小标量求值，实现中 M3-15）

- 状态：**实现中（M3-15）**
- 关联规范：§5.3（comptime 编译期求值/步数预算）、§5.2（值约束）
- 前置：RFC-0015（comptime 值参数）

## 1. 语法

```z
const N: usize = comptime {
    let a = 3;
    let b = 4;
    a * a + b * b        // 块尾表达式 = 编译期结果
};

fn main() -> i32 {
    let x: i32 = comptime { 1 + 2 * 3 };
    return x;             // 7
}
```

- `comptime { ... }` 是**表达式**（任意表达式位置）；块内允许：
  - `let`/`const` 声明（初始化为编译期标量表达式）；
  - 表达式语句（标量算术/比较/逻辑）；
  - `if` 表达式（条件必须是编译期 bool），分支块为编译期值；
  - `while` 循环（条件编译期 bool；循环体内可对 comptime 局部变量重新赋值？**M3-15 不允许赋值**，
    因此 while 仅用于有限计数且不会终止 → 预算触发；文档注明 M4 扩展可变 comptime 局部）。
  - 不支持：函数调用、字符串、I/O、堆分配、指针、结构体/数组、`unsafe`。
- 结果类型：整数（默认 i64；上下文期望整数类型且值可容纳时用期望类型）或 bool。
- **步数预算**：默认 100_000 步；超限 → 新诊断 **E0511**「comptime evaluation exceeded step budget」，
  报消耗点（块 span）。递归/循环嵌套计入。
- 限制（M4）：无 comptime 函数调用/反射/数组/代码生成；无可变 comptime 局部；无 comptime 参数注入。

## 2. 实现契约（Lead 已加）

- `ast.Expr.comptime_block: struct { block: *Block, span: Span }`；
- `types.ComptimeValue { is_bool, int_value: i128, bool_value }`；
- `types.Program.comptime_values: AutoHashMap(*const ast.Expr, ComptimeValue)`（checker 填，codegen 读）。

## 3. 分工

- frontend：parser 识别 `comptime`（上下文标识符）后接 `{` → comptime_block；instantiate/pipeline 穷尽 switch。
- semantics：checker 求值器（字面量/i128 算术/比较/逻辑/let/const/if/while/预算 E0511），结果写入
  Program.comptime_values，返回类型（bool 或期望整数类型/默认 i64）；错误 E0511。
- backend：codegen emit comptime_block 时查表输出字面量（int/bool 按表达式类型）；缺表 → E0901。
- tooling：fmt 对 comptime 块表达式格式化（`comptime {` 同行、块缩进、幂等）。

## 4. 验收

- e2e `tests/cases/comptime_blocks.z`：算术/let/if/嵌套/预算内循环（如 `while (i < 3)` 需赋值支持？
  若不支持则去掉循环用例）/用于 `let` 与 `const`/bool 结果。
- 负向：E0511 预算（大循环或无限 while 条件恒真）、未支持表达式（函数调用/字符串）报明确错误。
- 单测：parser/checker/codegen/fmt 各 +N；全部门禁不回归。
