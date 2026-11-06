# RFC-0005: 泛型聚合与方法的单态化

- 状态：**已实现（M2-3，2026-11-06）**
- 关联规范：§5.1（单态化）、§5.2（约束）、§5.4（去重）、§4.4（静态分发）、§9.6（布局）
- 前置：RFC-0004（泛型函数完整单态化，已实现）

## 背景

M2-2 完成了**泛型函数**的多实例化。M1 起泛型聚合（`struct/class/enum` 带类型参数）
一直被 `E0500` 拒绝："generic aggregate ... M2"。规范 §5.1 要求泛型类型同样编译期
单态化、无运行时类型信息；`List<T>`、`Map<K,V>` 等容器是 §14.1 标准库的必需基础。
本 RFC 补齐泛型聚合及其方法。

## 语法

```z
struct Box<T> {
    value: T

    fn get(self: &Box<T>) -> T {
        return self.value;
    }
    fn set(self: &mut Box<T>, v: T) -> void {
        self.value = v;
    }
}

struct Pair<A, B> {
    first: A
    second: B

    fn swap(self: &mut Pair<A, B>) -> Pair<A, B> {
        return Pair<A, B> { first: self.second, second: self.first };
    }
}

fn main() -> !void {
    var b: Box<i32> = Box { value: 7 };   // 类型实参由标注给出
    io.print_int(b.get() as i64);
    var p: Pair<i32, str> = Pair { first: 1, second: "x" };
    let q = p.swap();
}
```

规则：

1. 泛型聚合实例化点 = **类型出现的位置**：标注类型 `Box<i32>`、参数/返回类型、
   字段类型、局部 `let` 标注、`as` 转换目标等。
2. 结构体初始化可以省略类型实参（`Box { value: 7 }`），由**期望类型**解析到
   `Box$i32`；无法从上下文确定时报 `E0502`（附"请标注类型"提示）。
3. 方法（`self` 接收者的函数）随聚合实例化：`Box<i32>.get` 克隆为
   `Box$i32.get$` 并生成独立 C 函数；方法体中的 `T` 全部替换。
4. 嵌套实例化：`Box<Box<i32>>`、`Pair<A, Box<B>>` 递归单态化；去重按
   `(base_name, []TypeId)`。
5. 枚举亦可带类型参数：`enum Maybe<T> { none, some(T) }`；match 按实例化后的
   变体 payload 检查。
6. C 符号：实例类型 `z_g_<mangled>`（如 `z_g_Box_i32`），实例方法
   `z_g_Box_i32_get`；与用户命名空间隔离 + 撞名确定性后缀。

## 范围

| 能力 | 本 RFC |
|---|---|
| 泛型 struct/class 多实例化 + 字段布局 | ✅ |
| 泛型聚合的方法（使用聚合自身类型参数） | ✅ |
| 泛型 enum + payload 实例化 | ✅ |
| 嵌套泛型聚合 / 泛型函数与泛型聚合混用 | ✅ |
| 泛型聚合的等价实例化去重 | ✅ |
| turbofish `f<i32>(x)` / `Box<i32>(...)` 显式类型实参 | ⛔ M2-4 |
| 方法自身再带类型参数（`fn map<U>(...)`） | ⛔ M2-4（需函数值/闭包配合） |
| `comptime N: usize` 值参数（`FixedBuffer<T, N>`） | ⛔ M2-4 |
| 泛型聚合作值/动态分发（`dyn`） | ⛔ M3 |

## 语义与诊断

| 码 | 含义 |
|---|---|
| E0500 | 仍不支持的泛型形态（方法自身类型参数、值参数、turbofish、泛型聚合作值传参） |
| E0501 | 聚合类型参数约束不满足（保留） |
| E0502 | 无法从上下文推断泛型聚合的类型实参（需显式标注） |
| E0202/E0203 | 实例化后的字段/类型检查错误（消息含 mangled 实例名） |

布局：实例化后的字段顺序与对齐由 §9.5/§9.6 规则决定，可用 `@sizeOf` 查询；
不得因泛型引入隐式填充变化。

## 去重与产物

- 每个 `(聚合名, 类型实参列表)` 只生成一个 C typedef + 一组方法实现；
- 同一实例被多处使用（字段/参数/局部）只生成一份；
- 未实例化的泛型聚合声明不生成代码（§7.4）。

## 实施计划

1. Lead：RFC；无需契约变更（`Instantiation.struct_decl` 已存在；`ast` 不变）。
2. frontend：`instantiate.Env.structDecl()` / `enumDecl()` 深拷贝 + 字段/变体替换 + 测试。
3. semantics：类型位置上的聚合实例化、字段布局、方法克隆注册（`fn_sigs` 键
   `Box$i32.get`、`aggregate.methods`）、struct init 期望类型解析、嵌套/去重。
4. backend：实例化聚合的 C typedef/字段、struct init 与字段访问、方法调用解析、
   `z_g_` 命名与撞名隔离。
5. stdlib：`tests/cases/generic_aggregates.z` + 负向（无法推断 E0502、方法自身类型参数
   E0500）；std 可选示范（`std/collections.z` 的 `List<T>` 留 M2-4）。
6. Lead：集成、门禁、文档、提交。

## 门禁

- `zig build test` 全绿；`tests/run.sh` 正/负向全绿（新增 ≥1 正向 + ≥2 负向）；
- `Box<i32>`、`Box<str>`、`Pair<i32,str>`、`Box<Box<i32>>` 端到端输出正确；
- `--emit-c` 中每个实例 typedef/方法各 1 份（去重）；未实例化泛型无 C 符号；
- 旧 M2-2 泛型函数用例零回归。

---

## 实现记录（M2-3 落地）

- 契约 v1.6：`ast.EnumDecl` 新增 `generics`；parser 支持 `enum Name<T>` 声明（泛型 interface 仍不支持）。
- `instantiate.zig`：`Env.structDecl()` / `Env.enumDecl()` 深拷贝 + 类型替换（5 个专项测试）。
- checker：类型位置实例化（struct/class/enum）、`findInstantiation` 去重、约束 E0501、
  字段/方法/嵌套实例化、实例方法三趟克隆注册（`Box$i32.get`）、struct init 期望类型解析、
  泛型 enum `.variant`/`match`、E0500 收窄（未实例化/方法自身类型参数/值参数/turbofish）。
- codegen：实例 typedef `z_g_<mangled>`（如 `z_g_Box_i32`）、实例方法 `z_g_Box_i32_get`、
  struct init/字段/方法 lowering、泛型 enum 标签常量；泛型 base 声明不产码；
  每实例 typedef/方法各 1 份（去重）。
- stdlib：`std/collections.z`（`Box<T>`/`Pair<A,B>`）+ e2e `generic_aggregates.z` /
  `generic_enums.z` + 负向 E0500/E0501/E0502。
- **实现期发现并记录**：
  1. 显式类型实参 struct init（`Pair<B,A> { ... }`）parser 不支持，依赖期望类型形式
     `Pair { ... }`（RFC 规则 2）；turbofish 留 M2-4。
  2. RFC 示例 `swap -> Pair<A,B>` 在 `A != B` 时类型不成立，正确签名为 `-> Pair<B,A>`
     （实现与测试按此修正）。
- 验收：`tests/run.sh` 正向 23/23、负向 26/26；`zig build test` 815 项；fmt 63 文件幂等；
  `--emit-c` 中 5 个实例 typedef + 9 个实例方法符号、无泛型 base 符号、0 warning。
