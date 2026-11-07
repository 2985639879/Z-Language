# RFC-0019: 泛型 interface / impl / dyn（§5.2 收尾）

- 状态：**已实现（M2-25，2026-11-06）**
- 关联规范：§4.4（接口与动态分发）、§5.2（泛型 interface）、§5.1（单态化）、§19.1（测试）
- 前置：RFC-0005（泛型聚合）、RFC-0006（dyn 动态分发）、RFC-0015（comptime 值参数）

## 目标（M2-25 最小闭环）

补齐 §5.2 最后一项语言能力：**泛型 interface**（含泛型 impl 与泛型 dyn）：

```z
interface Container<T> {
    fn get(self: &Self) -> T;
    fn label(self: &Self) -> i64;
}

struct Box<T> { value: T }

impl Container<i32> for Box<i32> {
    fn get(self: &Box<i32>) -> i32 { return self.value; }
    fn label(self: &Box<i32>) -> i64 { return 1; }
}
impl Container<str> for Box<str> { ... }

let c: dyn Container<i32> = &bi;   // 实例化 vtable
let s = c.get();
```

- interface 声明可有 `GenericParam`（类型 + comptime 值参数）；
- impl 头允许两侧类型实参：`impl Container<i32> for Box<i32>`；
- `dyn Container<i32>` 解析为 `Type.named{"dyn Container$i32"}`，每个实例独立 vtable；
- 泛型 interface 方法自身再带类型参数 → E0500（M3）。

## 契约 v2.1

- `ast.InterfaceDecl.generics: []const GenericParam`
- `ast.ImplDecl.interface_args / target_args: []const *TypeRef`
- dyn 表示：`TypeRef.named{ name = "dyn Container", args = [i32] }`（保持 "dyn " 前缀约定）

## 语义

1. **实例化**：`Container<i32>` → `Program.interfaces["Container$i32"]`：
   methods 为按 `instantiate.Env` 克隆的 FnDecl（T 替换、Self 保留、方法名保持），
   `method_names` = 声明顺序（vtable 槽位）；参数个数/种类按 comptime 规则校验（E0500/E0202）；
   实例去重；base 模板不注册（避免空 vtable），直接写无参 `Container` → E0500。
2. **impl**：解析 interface_args/target_args（目标可为泛型聚合实例 `Box$i32`）；逐方法 conformance
   （Self→目标实例、T 已替换、签名兼容；缺方法/不匹配 E0202、未知方法 E0203、重复方法 E0201）；
   注册 `Program.impls{interface="Container$i32", target="Box$i32", fn_key="Box$i32.get"}`；
   重复实例对 → E0704。
3. **dyn**：`dyn Container<i32>` → `Type.named{"dyn Container$i32"}` + `Program.dyn_interfaces`
   记录实例名；coercion 用 `Program.implements("Container$i32","Box$i32")`；E0705/E0706 规则沿用
   （Self 非接收者/泛型方法不可 dyn）。
4. **codegen**：实例名 sanitize（`$`→`_`）→ `z_dyn_Container_i32`、`z_vt_Container_i32`（槽位=实例
   method_names 顺序）、thunk `z_vt_Container_i32_<Target>`；两实例（i32/str）符号独立；未用于 dyn
   的泛型 interface 不产码；缺槽/签名不符 E0901。

## 测试与门禁

- parser（131 tests）：泛型 interface 声明（含 comptime 参数）、impl 两侧 args、`dyn Container<i32>`/
  `?dyn Container<T>`、E0104 错误形态；instantiate 对 `dyn Container<T>` args 替换。
- checker（311 tests）：两不同 T impl + dyn 调用/方法返回 T/`@sizeOf`；负向 arity/kind、缺方法+
  签名不匹配、重复 impl、未 impl dyn、E0706。
- codegen（36 tests）：两实例 C 类型/vtable/thunk 独立、emit→zig cc→run、`-Werror`、旧 M2-5 dyn 零回归。
- e2e `tests/cases/generic_interfaces.z` **29/29 正向 + 51/51 负向**：static_i32=7/dyn_i32=7/
  dyn_label_i32=1/static_str=hi/dyn_str=hi/dyn_label_str=2/sizeof 16/16/一致性 true；
  负向 4 组 E0500/E0202/E0704/E0706。

## 限制

- interface 方法自身带类型参数 → E0500；关联类型/泛型方法 = M3；
- interface 实例不写 `Program.instantiations`（contract 无 interface kind，codegen 走
  Program.interfaces/impls）；
- 泛型 base interface 不直接可用（无参 → E0500）；impl 的 interface/target 仍限裸标识符；
- 泛型 interface 的 comptime 值参数复用 RFC-0015（未单独 e2e）。
