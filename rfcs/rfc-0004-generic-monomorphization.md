# RFC-0004: 泛型完整单态化（monomorphization）

- 状态：**已实现（M2-2，2026-11-06）**
- 关联规范：§5.1（单态化模型）、§5.2（约束）、§5.4（单态化预算/代码体积/去重）、
  §8.3(10)（去重）、§20.1（泛型变更须 RFC）
- 前置：M1 泛型函数仅支持**每个泛型函数一个实例化**（第二次不同实参报 `E0500`）

## 背景

v8.0 要求泛型采用编译期单态化、无运行时类型信息/装箱、并要求**等价实例化去重**与
代码体积门控（§5.4）。M1 已实现：

- 泛型函数语法 `fn f<T: C>(...)`（含接口/多约束、`comptime` 值约束的解析）；
- checker 通过替换表（`active_subst`）推断类型实参、检查约束、生成 mangled 名；
- 但 `Program.expr_types` 以 AST 节点为 key，**同一 AST 只能对应一套类型**，因此
  同一泛型函数的第二个实例化会覆盖第一个的类型信息 → M1 用 `E0500` 显式拒绝。

## 设计

### 词法/语法

无变化：`fn name<T: Constraint>(...)`，调用点 `f(x)` 由实参类型推断 `T`；
显式 `f<i32>(x)`（turbofish）不在本 RFC（M2-3，需 parser 消歧 `<>`）。

### 单态化 = AST 深拷贝 + 类型替换（`compiler/src/instantiate.zig`）

1. 每次新的（泛型函数, 具体类型实参列表）组合：
   - 由 checker 把 `[]TypeId` 转成源级 `[]*ast.TypeRef`（`TypeCtx.typeToRef`）；
   - `instantiate.Env{params, args}` 深拷贝 `ast.FnDecl`，把参数名换成具体类型引用，
     返回一份**独立 AST**（clone）；
   - 克隆体命名 `name$i32$str`（确定性 mangling），写入 `Program.fn_sigs` 与
     `Program.instantiations`；
   - checker 对克隆体按普通函数检查（`subst = null`）→ `expr_types` 以克隆节点为 key，
     各实例化互不覆盖。
2. **去重**（§5.4.3）：以 `(base_name, []TypeId)` 为 key，先查
   `Program.findInstantiation`；命中直接复用，不重复克隆/检查。
3. **递归/互递归**：`in_progress` 集合按 mangled 名防环；`f<T>` 体内调用 `g<T>` 时
   以克隆体的具体类型再次推断实例化，深度由 `generic_depth` 限制（超限报
   `E0509` 单态化深度超限，而非无限递归）。
4. **约束**：克隆后按具体类型检查接口/值约束；不满足报 `E0501`（附实例化点）。
5. 调用点：checker 在 `Program.call_mangled[call_expr] = mangled`，codegen 据此解析
   C 函数名；非泛型调用保持原路径。

### 代码生成

- 每个 `Program.instantiations` 中的函数克隆生成**一个** C 函数（mangled 名），
  与普通函数同样生成原型/函数体/`#line`。
- 泛型声明本身不生成代码（未被实例化则按需不生成，符合 §7.4 编译期按需）。
- 代码体积：去重后每个 `(base, type_args)` 只一份；单态化预算与体积门禁仍按 §5.4.2
  在 M3 落地（本 RFC 先保证去重正确性 + 记录实例化数量）。

### 范围（M2-2）

| 能力 | 状态 |
|---|---|
| 泛型函数多实例化（i32/i64/f64/str/指针/切片/数组/可空/错误联合） | ✅ 本 RFC |
| 泛型函数递归、嵌套实例化、`!T` 返回 | ✅ |
| 等价实例化去重 | ✅ |
| 泛型函数作为值（函数指针） | ⛔ 仍 E0500 |
| 泛型聚合（`List<T>` 等）多实例化、泛型方法 | ⛔ 仍 E0500（M2-3） |
| `comptime N: usize` 值约束实例化 | ⛔ 仍 E0500（M2-3） |
| turbofish / 显式类型实参 | ⛔ M2-3 |
| 单态化预算与代码体积门禁 | ⛔ M3（§5.4.2） |

## 诊断

| 码 | 含义 |
|---|---|
| E0500 | 泛型形态不支持（作为值、泛型聚合/方法、值约束实例化、参数个数不符） |
| E0501 | 约束不满足（保留现有消息，附实例化点与缺失接口方法） |
| E0502 | 类型实参无法从调用实参推断 |
| E0509（新增） | 单态化递归/深度超限（防无限展开，附实例化链） |

## 兼容性

- 旧代码：所有 M1 泛型函数（单实例化）语义不变；原本因第二次实例化报 E0500 的代码
  现在可以编译——是**放宽**而非破坏。
- ABI：C 符号名由 mangling 决定，v1 不承诺稳定 ABI（§13.4.6）。
- 去重规则确定性：类型实参按 TypeId（结构化 intern）比较，跨模块一致。

## 实施计划

1. Lead：契约 v1.5（`types.Instantiation.type_names`、`Program.call_mangled`、
   `Program.findInstantiation`、`TypeCtx.typeToRef`）+ `instantiate.zig` 桩 + build。
2. frontend：`instantiate.zig` 深拷贝 + 替换 + 单元测试。
3. semantics：checker 集成（多实例化、去重、递归、`call_mangled`、E0500 收窄、E0509）。
4. backend：C 产物按 `Program.instantiations` 生成，调用点解析 mangled 名。
5. stdlib：`tests/cases/generics.z` + 负向用例（E0500/E0501/E0502/E0509）。
6. Lead：集成、门禁、文档（`docs/m1-language.md` §5、spec-compliance、README、报告）。

## 门禁

- `zig build test` 全绿；`tests/run.sh` 正/负向数量增加且全绿；
- 同一泛型函数实例化 ≥4 种类型（含 struct/str/切片）端到端输出正确；
- 去重：`fn id<T>` 用同一类型两次调用只生成一份 C 函数（可用 `--emit-c` 计数断言）；
- 递归泛型调用（`depth<T>` 形状）不无限展开；
- 旧 M1 用例零回归。

---

## 实现记录（M2-2 落地）

- `compiler/src/instantiate.zig`（frontend）：`Env.typeRef` 类型替换 + `Env.fnDecl` 全 AST 深拷贝
  （8 个专项测试，覆盖全部节点类型、多参数、原 AST 不变、指针独立）。
- checker：`instantiateGenericFn` 重写 —— `findInstantiation` 去重、`typeToRef` 转实参、
  克隆体独立检查（独立 `expr_types`）、`call_mangled` 记录调用点、`in_progress` 防环、
  深度上限 64 → 新诊断 `E0509`；删除"每泛型函数单实例"的 M1 限制。
- codegen：按 `Program.instantiations` 生成每个实例的原型/函数体；调用点经 `call_mangled`
  解析；实例 C 名 `z_g_<sanitize(mangled)>` + 用户命名空间预登记 + 撞名确定性后缀
  （修复了 `max<T>` 实例与用户 `max_i32` 的 C 重定义冲突）。
- stdlib：`identity<T>` 5 类型、`find_max<T>` 双切片、`twice<T>` 嵌套、`or_error<T>`、
  `std.core.max_of<T>` 示范；负向 E0500/E0501/E0502/E0509。
- 去重证据：`tests/cases/generics.z` 生成的 C 中 10 个实例符号各 1 份定义，
  `z_g_identity_i32` 恰好 1 原型 + 1 定义；同类型 3 处调用未重复生成。
- 验收：`zig build test` 全绿；`tests/run.sh` 正向 21/21、负向 23/23；fmt 57 文件幂等。
- 已知限制：深度上限 64；泛型聚合/方法/函数作值/turbofish/comptime 值参数仍 E0500（M2-3）；
  C 符号前缀非 ABI 承诺。
