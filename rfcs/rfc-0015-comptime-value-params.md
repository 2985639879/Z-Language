# RFC-0015: `comptime N: usize` 值泛型参数

- 状态：**已实现（M2-19，2026-11-06）**
- 关联规范：§5.2（泛型语法：`comptime` 值参数、固定容量容器）、§5.1（单态化）、
  §5.4（去重/预算）、§3.3（固定长度数组）
- 前置：RFC-0004/0005（泛型函数/聚合单态化）、RFC-0007（显式类型实参）

## 背景

规范 §5.2 允许值参数（`comptime N: usize`），用于固定容量容器（如 `FixedBuffer<T, N>`、
`[N]T` 字段）。此前 checker 解析到 `comptime` 参数直接 E0500（M2-4 明确未实现）。
M2-19 实现**最小可用形态**：`usize` 值参数 + `[N]T` 数组长度 + 显式值实参。

## 语法

```z
struct Buf<T, comptime N: usize> {
    data: [N]T
    len: usize
}

fn first<T, comptime N: usize>(b: Buf<T, N>) -> T {
    return b.data[0];
}

fn main() -> !void {
    let a = Buf<i32, 4> { data: [4]i32{1, 2, 3, 4}, len: 4 };
    let b = Buf<i32, 8> { data: [8]i32{...}, len: 8 };
    let x = first<i32, 4>(a);     // 值实参显式给出
}
```

- 泛型参数列表：`comptime NAME: usize`（fn/struct/class/enum），类型必须为 `usize`
  （其它类型 E0500）。
- 类型实参列表允许**整数字面量**作为值实参（如 `Buf<i32, 4>`、`make<4>()`）；负数/表达式 E0104。
- 数组长度 `[N]T` 中 N 可为 comptime 参数名（`TypeRef.array_param`），实例化时替换为具体长度。

## AST 契约 v2.0

- `TypeRef.int_lit: u64`：值泛型实参（**不是类型**；出现在类型位置 → E0202）。
- `TypeRef.array_param: { name, elem }`：`[N]T`，N 为 comptime 参数名。
- `GenericParam.is_comptime: bool`：comptime 值参数（`usize`）。

## 语义

1. **分类校验**：comptime 参数只接受整数字面量实参（类型实参 → E0202）；类型参数只接受类型
   （int_lit → E0202）；参数个数/顺序不符 → E0500。
2. **实例化**：值参数按声明顺序与类型参数混排；`[N]T` 在字段/参数/返回/方法 receiver 中解析为
   `[4]i32` 等；实例键包含值（`Buf$i32$4` ≠ `Buf$i32$8`），去重/预算沿用 RFC-0004。
3. **显式性**：值实参**不可推断**——必须写 `f<i32, 4>(...)`；省略报 E0500 并提示显式实参。
4. **方法**：聚合参数表中的 comptime 参数可在方法体中使用（`[N]T`）；方法**自身**再带 comptime
   参数 → E0500（M2-19 最小形态）。

## 诊断（M2-19）

| 码 | 含义 |
|---|---|
| E0500 | 泛型值实参个数不符 / comptime 声明非 usize / comptime 函数未显式给值实参 / 方法自身 comptime 参数 |
| E0201 | `[N]T` 中 N 不是已声明的 comptime 参数（未知名字） |
| E0202 | 值实参给类型参数、类型实参给 comptime 参数、int_lit 出现在类型位置 |
| E0104 | 值实参语法错误（负数/表达式） |

## 测试与门禁

- parser/instantiate：comptime 参数语法、值实参、`[N]T`、混合实参、克隆替换（值替换 `[N]→[4]`）。
- checker：`Buf<i32,4>`/`Buf<i32,8>` 两实例、字段类型 `[4]i32`/`[8]i32`、方法、泛型函数返回
  `Buf<T,N>`、去重、`type_names` 含值；负向 E0200/E0201/E0202/E0500。
- codegen：两实例不同 C typedef/struct（`z_g_Buf_i32_4`/`z_g_Buf_i32_8`）、数组字段、`@sizeOf`；
  `-Wall -Wextra -Werror` 0 warning。
- e2e：`tests/cases/comptime_params.z`（两实例/首元素/长度/sum/@sizeOf），负向 5 组；
  `sh tests/run.sh` 全绿。

## 限制（M2-19）

- 值实参仅 `usize` 整数字面量（不支持 const 求值/表达式/bool/负值/float）。
- 值实参不可推断；方法自身 comptime 参数暂不支持；泛型 interface 仍 M3。
- codegen 依赖 checker 把 `array_param` 解析为 `array` 并把值编码进 mangled（`Buf$i32$4`）；
  若 mangle 规则变化需同步。

---

## 实现记录（M2-19 落地）

- AST v2.0：`TypeRef.int_lit`/`TypeRef.array_param`、`GenericParam.is_comptime`。
- parser：`comptime NAME: usize`（四类声明共用）；类型实参列表整数字面量（0x/0b/0o/下划线，越界 E0103；
  负数/表达式 E0104）；`[N]T`（N 标识符）→ array_param，`[N]T{...}` 数组字面量支持。
- instantiate：int_lit/array_param 克隆；值参数替换（`array_param` → `array{len}`，混合参数按位置）。
- checker（+9 tests，总 300）：int_lit 类型位置 E0202；array_param 值环境解析（未知 E0201）；
  `GenericArgList`/`resolveGenericArgs` 分类校验（值↔类型错配 E0202、个数 E0500、非 usize E0500）；
  mangled 含值（`Buf$i32$4` ≠ `Buf$i32$8`）；泛型函数带 comptime 参数不建 base sig、须显式实参；
  方法最小形态（聚合参数表含 comptime N），方法自身 comptime → E0500。
- codegen（+178 及 M2-19b 修复）：mangleRef int_lit；array_param 泄漏 E0901 防御；generic base
  收集 lenient 占位；两实例 `z_g_Buf_i32_4`/`z_g_Buf_i32_8`；**M2-19b** 修复 LICM len 提升对
  `&generic-aggregate` 生成 `(b).len` 的 bug（统一 `->`）与 hoist temp 复用（0 warning）。
- e2e：`tests/cases/comptime_params.z`（两实例/首元素/len/sum/@sizeOf 24 vs 40；输出
  `first4=1 first8=10 len4=4 len8=8 sum4=10 sum8=360 sizeof4=24 sizeof8=40 sizeof_arr4=16
  sizeof_arr8=32`）；负向 5 组（E0500 arity/non-usize、E0202 类型↔值、E0201 未知 N）；
  `sh tests/run.sh` **28/28 + 47/47**。
- 回归：`zig build test` rc=0；`tests/run.sh` 28/27→28+47；fmt 122 文件 canonical；corpus 0 warning。
- 限制：值实参仅 usize 字面量、不可推断、方法自身 comptime 参数、泛型 interface 仍 M3。
