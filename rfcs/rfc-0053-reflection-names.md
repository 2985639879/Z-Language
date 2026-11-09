# RFC-0053: comptime 反射遍历（@typeName/@fieldName/@variantName + comptime str）

- 状态：**已实现（M3-36，2026-11-08）**
- 关联规范：§5.3（comptime 反射类型结构）
- 前置：RFC-0050（反射原语）、RFC-0004（comptime 块）

## 1. types.zig（Lead 冻结扩展）

- `ComptimeValue.str_value: ?[]const u8 = null`：comptime 字符串结果（arena-owned）。

## 2. parser

- 白名单加入 `@typeName`/`@fieldName`/`@variantName`；`@fieldName(T, i)`/`@variantName(T, i)` 支持
  「类型,」后接表达式索引（type_arg=T，args=[index_expr]）；`@typeName(1+1)` 回退表达式参数。

## 3. checker

- `CtValue.str: []const u8` 变体；`ctEvalBuiltin` 处理：
  - `@typeName(T)` → 类型显示名（describe：primitive/命名/数组递归/指针等）；
  - `@fieldName(T, i)` → struct/union/class 第 i 字段名（0-based；越界/非聚合 E0512）；
  - `@variantName(T, i)` → enum 第 i 变体名（0-based；越界/非 enum E0512）。
- `exprComptimeBlock` 新增 `.str` 分支：期望注解为 str（或不匹配 → E0202），写
  `Program.comptime_values.str_value`，返回 `t_str`。
- 证据：e2e `tests/cases/comptime_reflection_names.z`（TN=Point/F0=x/F1=y/V1=green）+ 负向
  E0512_fieldname_oob（@fieldName(Point,5)）/ E0512_variantname_nonenum（@variantName(Point,0)）；
  run.sh **40/40 + 69/69**。

## 4. codegen

- `comptimeExpr` 新增 `str_value` 分支：zstr 字面量（转义），`ty = Ty.str`；`known_len` 记录长度。

## 5. 门禁

- `zig build test` rc=0；run.sh **40/40 + 69/69**；专项 e2e 全绿；fmt **231 文件**；docs_check PASS；
  coverage gate PASS；code_size PASS；lint gate 47 文件 0 error/23 warning。
- 限制（M4）：仅 comptime 块内（块外这些 builtin 未接入运行时）；无 @typeInfo 完整结构体/字段类型
  遍历/编译期代码生成；@fieldName 不含 enum 变体（用 @variantName）；索引必须是非负整数常量。
