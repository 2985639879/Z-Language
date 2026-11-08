# RFC-0004: comptime 块表达式（最小标量求值，实现中 M3-15）

- 状态：**已实现（M3-15，标量 comptime 块求值 + 步数预算 E0511；无函数调用/反射/数组/代码生成 M4）**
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
  - `while` 循环（条件编译期 bool）；循环体内可对 comptime 局部变量**重新赋值**（`i = i + 1;`），
    需支持 `let mut` 局部；无新的 let 逃逸；循环预算计入。
  - 不支持：函数调用、字符串、I/O、堆分配、指针、结构体/数组、`unsafe`。
- 结果类型：整数（默认 i64；上下文期望整数类型且值可容纳时用期望类型）或 bool。
- **步数预算**：默认 100_000 步；超限 → 新诊断 **E0511**「comptime evaluation exceeded step budget」，
  报消耗点（块 span）。递归/循环嵌套计入。
- 限制（M4）：无 comptime 函数调用/反射/数组/代码生成；无 comptime 参数注入。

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

## 5. 实现记录（M3-15）

- parser：`comptime { ... }` 在 primary 位置解析为 `Expr.comptime_block`（与泛型 `comptime N: usize`
  区分）；block-like 语句免分号；instantiate 深克隆块内节点。
- checker：独立 CtEnv 求值器（arena 作用域链、i128/bool、int 字面量含进制/`_`、let/const/var
  + 复合赋值、一元 `-`/`not`/`~`、算术/比较/逻辑 `and`/`or` 短路/位运算、if 表达式、while、嵌套块、
  块尾值）；预算 100_000 步（E0511）；不支持表达式 E0512；str/float 上下文 E0202；结果写入
  `Program.comptime_values`（bool 或期望整数类型/默认 i64）。
- codegen：查表输出 C 字面量（bool true/false、整数十进制、负数 `(-N)`），缺失 E0901；coverage/
  reachability 跳过 comptime 块（无运行时执行）；pipeline try/未使用扫描递归块内。
- fmt：`comptime {` 表达式帧（下一 token 为 `{` 才建帧），块缩进/尾表达式/闭合邻接 idempotent；
  泛型 `comptime N: usize` 不受影响。
- 证据：parser **141**、instantiate **161**、checker **361**、codegen **54**、pipeline **464**、
  fmt **220**；e2e `tests/cases/comptime_blocks.z`（x=7/y=6/N=25/flag=true/pick=20/calc0=6/calc1=7）；
  负向 E0511（无限循环预算）、E0512（comptime 内函数调用）；run.sh **32/32 + 59/59**。
- 限制（如实，M4）：无 comptime 函数调用/反射/数组/字符串/指针/unsafe/嵌套 comptime；无
  break/continue/return；comptime 内不能引用外层 const/变量；整数 i128 中间表示不模拟目标类型溢出；
  结果仅标量；块内 let 类型标注不参与校验。
