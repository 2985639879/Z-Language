# RFC-0002: 具体错误集（concrete error sets）与穷尽性检查

- 状态：**已实现（M2-1，2026-11-06）**
- 关联规范：§6.1.3（错误集可具体化、`match` 穷尽性）、§6.2、§3.1（显式优于隐式）、
  §19.2 门禁 5、§22（错误处理检查清单）
- 前置：RFC-0001（分号语法）

## 背景

M1 的错误模型是**全局错误码**：`!T` 表示"可能失败"，错误名按字符串 intern 成全局
`u32`（`Program.error_names`），`catch`/`match` 只能按名字比较，无法在编译期回答：

1. 这个函数究竟可能返回哪些错误？
2. 调用方 `match` 是否覆盖了全部错误（穷尽性）？
3. `try f()` 把 `f` 的错误并入当前函数错误集时，当前函数是否允许这些错误？

规范 §6.1.3 明确要求"错误集可具体化……调用方 `match` 必须被编译器检查是否穷尽"。
M1 以 `E0605`（明确报未实现）占位。RFC-0002 补齐该能力，**不引入**错误 payload
（payload 属 RFC-0003）。

## 语法

### 错误集声明（顶层）

```z
error FileError {
    not_found
    permission_denied
    is_a_directory
}
```

- 变体一行一个或逗号分隔（与 enum 一致），无 payload（M2-1）。
- 错误集名与变体名在同一编译单元内必须唯一（跨错误集重复变体名报 `E0607`）；
  M2 允许跨 set 重复 + 限定写法（`FileError.not_found`）。

### 显式错误联合类型

```z
fn read(path: str) -> FileError![]u8 { ... }   // 只允许 FileError
fn read_any(path: str) -> ![]u8 { ... }        // 推断集：由函数体推导
```

- `Set!T` 是**精确契约**：函数体内 `return error.X;`、`try f()`（`f` 的错误集）、
  未捕获的失败调用，错误都必须属于 `Set`；否则 `E0606`。
- 若函数标注 `Set!T`，其错误集**恰好为 Set**（不因实现而扩大）；允许缩小（实现只用
  其中部分变体，lint `L0006` 提示未使用变体）。
- `!T`（推断）保留：错误集由函数体并集推导，可包含"任意错误"（当调用未标注的
  函数时）；调用未标注函数会令推断集退化为 `any`（`!T` 的旧行为）。

### 错误值

```z
return error.not_found;        // 由上下文推断所属集合；有歧义时报 E0607
catch |err| { ... }            // err 的类型 = 操作数的错误集（或 any）
```

### 穷尽 match

```z
let data = read(path) catch |err| {
    return match err {
        .not_found => Config.default(),
        .permission_denied => return err,
        .is_a_directory => return err,
    };
};
```

- 若 `err` 的集合是具体错误集，`match` 必须列出全部变体或带 `else`；
  缺失分支报 `E0608`（列出缺失变体）。
- 对 `any` 错误集，`match` 必须带 `else`（E0608）。

## 语义规则

| 规则 | 诊断 |
|---|---|
| 函数标注 `S!T` 时，`return error.X;` 要求 `X ∈ S` | E0606 |
| `try f()` 在标注 `S!T` 的函数中要求 `errors(f) ⊆ S` | E0606 |
| `!T` 推断集 = 函数体所有错误来源的并集；任一来源为 `any` 则整体为 `any` | — |
| `match err` 必须穷尽具体集（或 `else`） | E0608 |
| 错误集/变体名重复 | E0607 |
| `error.NAME` 无法推断所属集 | E0607 |
| 具体集函数未使用的变体 | L0006（warning） |

**与 M1 兼容**：所有现有 `!T` 代码语义不变（推断集，行为等同全局码）；C ABI 不变
（错误仍是 `uint32_t` 全局码，0=ok）。因此 RFC-0002 是源码级增量，不破坏 M1 程序。

## C 后端映射（不改变 ABI）

1. 每个错误集变体仍分配全局唯一 `u32`（`zrt_register_errors` / `Program.error_names`）。
2. `Set!T` 与 `!T` 的 C 返回类型相同（`zerr_T` / `uint32_t`）。
3. `match err`：按集合变体的代码常量生成比较链；具体集且穷尽时**不需要** default
   分支（但生成 `unreachable` 保护，防止 ABI 被外部错误码破坏 —— 用 `zrt_panic`）。
4. 错误名表 `zrt_error_name(code)` 增加集合名信息（调试友好）。

## 实施计划（M2-1，四个并行工作流）

1. frontend：AST `error_set_union` + `error` 声明 + parser + 测试（约 2h）。
2. semantics：错误集收集/传播/成员检查/穷尽性 + 测试（约 3h）。
3. backend：集合常量生成、`match err` 穷尽 lowering、错误名表（约 1.5h）。
4. stdlib/docs：至少一个 std 模块改用具体错误集（如 `std.mem` 的 Arena）+ 正/负向用例 +
   文档更新（约 1.5h）。
Lead：契约变更（ast/types v1.4）、集成与门禁、RFC 决议。

## 门禁

- 负向：`error_set_mismatch`（E0606）、`match_non_exhaustive_error`（E0608）、
  `duplicate_error_variant`（E0607）。
- 正向：具体集函数 + 穷尽 match + `try` 传播链；M1 全部旧用例保持绿。
- `tests/run.sh` 正/负向数量各 +≥3；`zig build test` 全绿。

## 未决

- 错误 payload（`error.not_found(path)`）→ RFC-0003。
- 跨模块错误集 re-export 与可见性 → 随 §13 包管理。
- `anyerror` 显式写法是否加入 → 暂不（M2 只在推断中隐式出现）。

---

## 实现记录（M2-1 落地）

- parser：`error` 为上下文关键字（未改 token 冻结契约），支持 `error Name { ... }`、`pub error`、
  `Set!T`（含嵌套 payload）；空集合允许。
- checker：错误集收集 + `E0607`；`Set!T` 成员/传播 `E0606`；`match err` 穷尽性 `E0608`；
  变体注册进全局错误码表（0=ok，确定性分配）；旧 `!T` 语义不变。
- codegen：`Set!T` 与 `!T` 同 C 类型（ABI 不变）；`Z_ERR_<name>` 常量；
  `match err` → 比较链，穷尽时以 `zrt_panic` 静态消息保护。
- fmt：`error` 声明与 `Set!T` 格式化（幂等）。
- stdlib：`std/mem.arena_init` 改为 `AllocError!Arena` 示范；新增 errorsets 正/负向用例。
- **M2-1 取舍**：错误变体名全局唯一 ⇒ 非空集合间不存在真子集传播（同集/空集收窄合法）；
  推断 `!T` 仍视为 any（M2.2 收紧）；`L0006` 未使用变体 warning 未实现。
- 验证：`zig build test` 600 项；`tests/run.sh` 正向 20/20、负向 19/19；fmt 52 文件幂等。

---

## 附注（M2-10）：E0607 放宽为错误集内唯一

实现 M2-10 时发现 `std.http` 与 `std.channel` 都需要 `.invalid` 等常用变体，全局唯一会阻止
同一程序 import 多个 std 模块。经评审采取 **M2 简化**：

- E0607 仅在同一 `error Set { ... }` 内重复变体时报错；不同错误集可声明同名变体。
- C ABI 不变：变体名仍注册为**全局唯一错误码**，不同集的同名变体共享同一码（语义等价）。
- `return error.x` / 传播仍须 x 属于函数声明错误集的成员（E0606 不变）。
- `match error.NAME` 在跨集同名时无法确定集合 → 仍报 E0607，要求先绑定错误值再 match。
- 模块顶层符号（const/extern/helper）仍是合并后的全局命名空间（M2 现状），std 模块用前缀
  （`http_`/`chan_`）避免 E0201；M3 若引入模块命名空间/错误集命名空间再调整 ABI。
