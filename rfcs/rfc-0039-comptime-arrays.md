# RFC-0039: comptime 整数数组/编译期查找表

- 状态：**已实现（M3-22，2026-11-08）**
- 关联规范：§5.3（comptime 编译期生成的查找表）、§14.1（常量表）
- 前置：RFC-0004（comptime 块）、RFC-0037（comptime 函数调用）

## 1. 语法与求值

- **无类型数组字面量**：`[e1, e2, ...]`（parser：typed `[N]T{...}` 优先试解析，失败静默回退无类型；
  `[]` → E0104；尾逗号/多行 trivia 允许；`xs[0]`/slice 不变）。
- comptime 求值器支持**整数数组值**（CtValue.array）：
  - 数组字面量（无类型/typed 两种 AST；元素必须 comptime 整数、长度 1..64）；
  - 常量下标 `a[i]`（i comptime 整数，越界 → E0512）；
  - 数组局部 `let` 与块尾数组值；`var` 数组元素赋值暂不支持（E0512）。
- 结果类型必须来自期望 `[N]T`（T 整数）：无期望/非数组 → E0512；元素类型非整数 → E0512；
  长度不符 → E0202；元素超出元素类型范围 → E0202。
- 写回 `Program.comptime_values[block_expr].array_items: ?[]const i128`（arena 所有）。

## 2. 代码生成

- 全局/函数级 `const`：`static const <ctype> zconst_x[N] = { ... };`（raw C 数组；负元素 `(-N)`）；
  记录 raw const 名，使 `TBL[i]` 生成 `(zconst_x_TBL)[i]`（不是 `.d[i]`）。
- 局部 `let`：无逃逸 → `T xs[N] = (T[N]){ ... };`（C99 compound literal）；逃逸保守回退包装类型。
- 缺失 `array_items`/非数组/长度不符 → E0901；标量 int/bool 路径不变。

## 3. 证据

- parser **145**（+4：无类型字面量/嵌套/typed 回归/E0104 恢复）、checker **382**（+7：const TBL/
  局部 let/常量下标/长度 E0202/非整数 E0512/越界 E0512/无期望 E0512）、codegen **58**（+4：
  static 数组/compound literal/负元素/E0901）、pipeline **490**。
- e2e `tests/cases/comptime_arrays.z`（TBL[2]=3、SQUARES[4]=16、PICKED=8、local[1]=20）；
  负向 E0512（越界下标）、E0202（长度不符）；run.sh **36/36 + 61/61**。
- 真实 C：`static const int32_t zconst_ctarr_TBL[4] = {1, 2, 3, 4};`
  `int32_t xs[4] = (int32_t[4]){5, 6, 7, 8};`

## 4. 限制（M4）

仅整数数组（1..64 元素）；无嵌套/字符串/指针数组；数组不能作 comptime 函数参数/返回值；
无数组元素赋值/切片/非常量下标；元素类型推断需显式 `[N]T` 注解；逃逸局部回退包装类型。
