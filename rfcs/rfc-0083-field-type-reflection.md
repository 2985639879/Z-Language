# RFC-0083: 编译期字段类型反射 `@fieldTypeName` / `@fieldTypeKind`

- 状态：**已实现（M3-69，2026-11-09）**
- 关联规范：§5.3（编译期求值与反射）
- 前置：RFC-0004（comptime 块）、M3-33/36（类型布局与反射内置）

## 1. 动机

连接 `@fieldCount`/`@fieldName`（已有）之后，comptime 代码可以**枚举**结构体字段，但拿不到
「这个字段是什么类型」，因此无法按字段类型分派（例如「为所有整数字段生成累加器」）。本轮补上
这一个缺口。

## 2. 实现

| 内置 | 返回 | 说明 |
|---|---|---|
| `@fieldTypeName(T, i)` | `str` | 第 i 个字段的类型名（与 `@typeName` 同一套命名） |
| `@fieldTypeKind(T, i)` | `u8` | 第 i 个字段的类型种类码（与 `@typeKind` 同一套编码：0 整数、1 float、2 bool、3 char、4 str、5 结构体、6 枚举、7 数组、8 指针/函数、9 接口/dyn、10 其它） |

实现位置：
- `compiler/src/parser.zig`：`builtinTakesTypeArg` 白名单加入两个新名字（第一个参数按类型解析）；
- `compiler/src/checker.zig`：comptime 求值器新增分支，从 `Program.aggregates[tn].fields[i].ty`
  取 `TypeId`，再复用 `describe()` / `typeKindCode()`；
- 非聚合类型、下标越界、索引非编译期常量都会给出明确诊断（`@fieldTypeName requires a struct,
  union or class type` / `index is out of bounds`），**不静默返回 0/空串**。

## 3. 证据

- 新增 e2e `tests/cases/comptime_reflection_fieldtypes.z`（`run.sh` 正向用例，**50/50**）：
  ```
  struct Mixed { a: i32, b: str, c: bool, d: [4]u8 }
  FC=4            # @fieldCount
  K0=0            # @fieldTypeKind(…,0) = 整数
  K1=4            # @fieldTypeKind(…,1) = str
  K2=2            # @fieldTypeKind(…,2) = bool
  N0=i32
  N1=str          # @fieldTypeName
  ```
- `docs/m1-language.md`：把「comptime 块/反射」从"未实现"更正为**已实现**，并补 §5.3.1
  反射内置表格（含本轮两个新内置与种类码说明）——此前该行是过时描述。
- 全量门禁：`zig build test` rc=0、run.sh 50/50+71/71、`./z test std` 51、tests/tls13 24/24、
  fmt 258 文件、docs_check PASS、lint gate 57 文件 0 error/46 warning。

## 4. 限制（M4）

- 仍**不能**用反射生成新类型或函数（`@typeInfo` 完整结构化视图、comptime 代码生成未实现）；
- 嵌套/指针字段只给出类型种类码，不递归展开字段；
- 反射仅在 `comptime { ... }` 内可用（运行期不可用，与 Zig 一致的编译期语义）。
