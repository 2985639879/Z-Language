# RFC-0007: 显式类型实参（turbofish）与泛型方法单态化

- 状态：**已实现（M2-6，2026-11-06）**
- 关联规范：§5.2（泛型语法/约束）、§5.1（单态化）、§5.4（去重/预算）、§7（`@sizeOf` 内建）
- 前置：RFC-0004（泛型函数单态化）、RFC-0005（泛型聚合）

## 背景

M2-2/M2-3 完成了泛型函数与泛型聚合的单态化，但类型实参只能由**实参类型推断**：

1. 无法显式指定：`fn make<T>() -> ?T` 这类无实参泛型函数只能靠结果类型标注（`let x: ?i32 = make();`），
   或在无法推断时报 E0502。
2. 结构体初始化只能依赖期望类型：`let b: Box<i32> = Box { value: 1 };`，不能写 `Box<i32> { value: 1 }`。
3. `@sizeOf(T)` 内建只接受表达式，`@sizeOf(dyn Shape)` / `@sizeOf(i32)` 无法写在源码里（M2-5 已由
   backend 支持 AST 类型形态，但 parser 未产出）。
4. 方法自身带类型参数（`fn map<U>(self: &Box<T>, u: U) -> ...`）仍报 E0500。

本 RFC 补齐以上语法（`comptime N` 值参数、泛型 interface 仍留后续）。

## 语法

### Turbofish 显式类型实参

```z
fn make<T>() -> ?T { ... }

let a = make<i32>();              // 显式类型实参
let b = make<str>();
let m = find_max<i32>(items);     // 与推断混用：显式优先
```

- 形式：`callee<T1, T2, ...>(args)`；`<...>` 必须**紧贴** callee（无空白），且 `>` 后紧跟 `(`
  或 `{`，以与比较运算 `a < b` 消歧（词法相邻判定 + 括号平衡扫描）。
- 类型实参个数必须等于泛型参数个数（否则 E0500）；约束按显式实参检查（E0501）。
- 非泛型函数带类型实参 → E0500。

### 显式类型实参的 struct init

```z
let b = Box<i32> { value: 7 };          // 显式实例化，不依赖期望类型
let p = Pair<str, i32> { first: "x", second: 1 };
```

- 与期望类型冲突时：显式类型实参优先并做兼容性检查（不兼容 → E0202）。
- 显式类型实参可用于无上下文位置（如 `return Box<i32> { ... };`）。

### `@sizeOf(T)` 类型实参

```z
const n = @sizeOf(i32);
const d = @sizeOf(dyn Shape);
const p = @sizeOf(Point);
const s = @sizeOf([16]i32);
```

- `@sizeOf` 的实参解析为**类型**（TypeRef），而不是表达式；其余内建仍按表达式解析。
- 结果在编译期求值：生成 `sizeof(C 类型)`；对 `dyn I` 为 2 字（见 ABI 文档）。

## 泛型方法（方法自身类型参数）

```z
struct Box<T> {
    value: T

    fn map<U>(self: &Box<T>, f: fn (T) -> U) -> Box<U> { ... }   // 函数值 M3 前不启用
}
```

M2-6 支持**不依赖函数值**的泛型方法形态：

```z
struct Box<T> {
    value: T

    fn with<U>(self: &Box<T>, other: U) -> Pair<T, U> {
        return Pair { first: self.value, second: other };
    }
}
```

- 实例化键：`<aggregate-mangled>.<method>$<type-args>`，如 `Box$i32.with$str`；
  去重与深度限制沿用 RFC-0004（E0509）。
- 调用 `b.with("x")` 由实参推断 U，或 `b.with<str>("x")` 显式指定。
- 方法自身类型参数不能出现在 vtable（`dyn` 调用泛型方法 → E0706，既有）。
- 仍不支持：方法泛型参数出现在**接收者**类型之外但无法从实参推断的情形（E0502）；
  以函数值/闭包作为泛型参数（函数值 M3）；`comptime N` 值参数（M2-7）。

## 范围

| 能力 | M2-6 |
|---|---|
| `f<T>(x)` turbofish（函数调用） | ✅ |
| `Type<T> { ... }` 显式实例的 struct init | ✅ |
| `@sizeOf(Type)` | ✅ |
| 泛型方法（方法自身类型参数，无函数值） | ✅ |
| `comptime N: usize` 值参数、泛型 interface、闭包/函数值 | ⛔ M2-7 |
| 单态化预算与代码体积门禁（§5.4） | ⛔ 下一轮（本 RFC 不做） |

## 诊断

| 码 | 含义 |
|---|---|
| E0500 | 类型实参个数不符 / 非泛型目标带类型实参 / 泛型方法形态不支持 |
| E0501 | 约束不满足（显式或推断的实参） |
| E0502 | 无法推断类型实参（无上下文且未写 turbofish） |
| E0202 | 显式类型实参与期望类型不兼容 |
| E0706 | dyn 调用泛型方法（既有） |

## 解析消歧规则

`<` 有两种含义：比较运算与类型实参列表。判定顺序：

1. 若 `<` 与前一个 token **相邻**（无空白/换行）且从 `<` 起做括号平衡扫描能在同层遇到 `>`，
   且 `>` 后紧跟 `(`（调用）或 `{`（struct init），则按类型实参解析；
2. 否则按比较运算解析（`a < b`、`a < b and c > d` 不受影响）。
3. 解析失败（类型实参内出现非法 token）时报 E0104 并恢复为比较表达式，避免误伤。

## 实施计划

1. Lead：AST v1.8（`Expr.call.type_args`、`Expr.struct_init.type_args`、`Expr.builtin.type_arg`）+ 本 RFC。
2. frontend：parser 三处语法 + `instantiate.zig` 克隆新字段 + 测试。
3. semantics：显式实参解析/约束/推断优先级、`@sizeOf` 类型解析、泛型方法实例化（键/去重/call_mangled）+ 测试。
4. backend：struct init 显式类型、call mangled 解析、`@sizeOf` 类型、泛型方法调用（receiver + call_mangled）+ 测试。
5. tooling：fmt 支持 turbofish/显式 init/`@sizeOf(Type)` 排版（`f<i32>(x)` 紧贴、幂等、format→parse 门禁）。
6. stdlib：`tests/cases/generics_explicit.z` + 负向（E0500 个数、E0501 约束、E0502 推断、E0202 冲突）+ 示例。
7. Lead：集成、门禁、文档、提交。

## 门禁

- `zig build test` 全绿；`tests/run.sh` 正/负向全绿；
- turbofish 与推断两条路径生成**相同**实例（去重后一份 C 函数）；
- `@sizeOf(i32)`=4、`@sizeOf(dyn Shape)`=16（64 位）、`@sizeOf([16]i32)`=64；
- fmt format→parse 矩阵覆盖 turbofish；旧 M2 用例零回归。

---

## 实现记录（M2-6 落地）

- AST v1.8：`Expr.call.type_args`、`Expr.struct_init.type_args`、`Expr.builtin.type_arg`。
- parser：turbofish（`adjacentToPrevious` + 括号平衡扫描 + 后接 `(`/`{`，失败回退比较并保留 E0104）；
  `Box<i32>{...}`；`@sizeOf` type-first（失败静默回退表达式）。消歧用例见 parser 测试。
- checker：显式实参优先/全有或全无（部分显式 E0500）、个数 E0500、约束 E0501、显式 init 冲突 E0202；
  `@sizeOf` 类型解析；泛型方法实例化（`Box$i32.with$str`、combined Env、去重、E0509、方法体内再实例化）。
- codegen：`sizeof`、显式 init 字面量、泛型方法实例/receiver 调用、turbofish 与推断共用同一 C 函数；
  dyn vtable 进一步按需（未用的 impl 不产 thunk/vtable）。
- fmt：与 parser 一致的 `<` 消歧；turbofish/显式 init/`@sizeOf` 紧贴排版；≈711 例属性矩阵（parse 0 + 幂等）。
- 验收：正向 25/25、负向 37/37、`zig build test` 绿、fmt 78 文件 canonical+parseable。
- 已知限制：部分显式+部分推断 E0500；显式 init 左侧仅裸类型名；泛型方法作值/`comptime N`/泛型 interface 留 M2-7。
