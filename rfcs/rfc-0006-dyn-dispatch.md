# RFC-0006: `dyn` 动态分发与接口一致性

- 状态：**已实现（M2-5，2026-11-06）**
- 关联规范：§4.4（接口分发：默认静态、显式 `dyn`、禁止隐式 vtable、vtable 版本化）、
  §4.3（接口一致性）、§9.5（布局可预测）、§7.4（按需引用）
- 前置：M1/M2 已实现 interface + impl + 静态分发；`dyn Shape` 目前直接报 `E0604`。

## 背景

规范 §4.4：
1. 接口默认**静态分发**（已实现）。
2. 需要运行时多态时使用 `dyn Interface`，`dyn` 是显式标记，产生 vtable 与间接调用开销，
   必须在 API 文档中说明（本 RFC）。
3. **禁止隐式动态分发**：不加 `dyn` 的接口引用不得产生 vtable。
4. vtable 内存布局由项目定义并版本化；跨 ABI 边界的 `dyn` 必须显式声明兼容性。

本 RFC 定义 `dyn` 的语义、内存布局与 C ABI 映射；同时补齐 §4.3 接口一致性检查。

## 语义

### 类型与表示

`dyn Shape` 是**胖指针**（fat pointer）：

```z
// 逻辑表示（编译器内部）
struct { ptr: *void, vt: &const VTable_Shape }
```

- 大小 = 2 个字；`@sizeOf(dyn Shape)` 可查询（§9.5 布局可预测）。
- `dyn Shape` 只能由**借用**构造：`let d: dyn Shape = &p;`（见下"构造"）。
  这样 vtable 指向的对象生命周期由借用检查器约束（M1 语句级 / M2 绑定级），
  `dyn` 不拥有对象，**不引入隐藏分配**（§9.1）。
- `?dyn Shape` 是"可空胖指针"，用可选结构表示。

### 构造（coercion）

1. 允许把 `&T`（`T: impl Interface`）赋给 `dyn Interface`（let/参数/返回/字段初始化）。
   `&mut T` 同样允许（vtable 中的方法按接口签名以 `void*` 传入，`&mut` 语义由用户契约保证；
   M2 仅支持 `&T` 与 `&mut T` 两种来源）。
2. 允许 `dyn X` → `dyn X`（恒等），`dyn X` 不能转换为具体类型（无 downcast；M3 可加显式 downcast API）。
3. 目标类型必须存在 `impl Interface for T`，否则 **E0705**；重复 impl → **E0704**。
4. 把具体类型值（非借用）赋给 dyn：**E0705**（提示 `&p`），避免复制/所有权歧义。
5. 返回 `dyn Shape` 的 `&p` 若指向局部变量，沿用"引用不可逃逸"规则报错（E03xx）。

### 方法调用

- 接收者静态类型是 `dyn Interface` → 通过 vtable 间接调用：`d.vt->method_i(d.ptr)`；
  方法参数/返回类型按接口声明。
- 接收者静态类型是具体 `T` → 保持静态分发（零 vtable，§4.4.1）。
- `dyn` 接收者的方法**不能**是泛型方法（E0706，vtable 无法承载）。

### 接口一致性（§4.3）

`impl Interface for T` 必须：
1. 实现接口声明的全部方法（缺失 → E0202，现有，附方法名）；
2. 每个方法签名与接口声明兼容（参数个数/类型、返回类型；`Self` 解析为 T；mismatch → E0202）；
3. impl 中出现接口未声明的方法 → E0203（现有）；
4. 同一 (Interface, T) 只允许一个 impl（→ E0704）；
5. 接口方法使用 `Self` 作为返回/参数类型（除接收者）时，禁止 `dyn` 使用该接口（E0706）。

## C ABI 与 vtable 布局（版本化）

```c
/* 每个接口一份 vtable 类型，槽位 = 接口方法声明顺序（永不重排） */
typedef struct z_vt_Shape {
    double (*slot0)(void* self);          /* area */
    void   (*slot1)(void* self, int32_t); /* scale */
    uint32_t vt_version;                  /* Z_VT_VERSION，布局版本 */
} z_vt_Shape;

/* dyn 值：胖指针 */
typedef struct z_dyn_Shape {
    void* ptr;
    const z_vt_Shape* vt;
} z_dyn_Shape;
```

- **布局版本**：`Z_VT_VERSION = 1`（`runtime/zrt.h`），任何改变槽位顺序/类型的变更必须递增，
  并在文档（本 RFC + `docs/language-abi.md`）记录；跨 ABI 边界的 dyn 必须声明
  `extern "z-abi-v1"`（M3 落地，M2 仅文档化）。
- vtable 实例命名 `z_vt_<Iface>_<Type>`，为每个 impl 生成**一个** thunk：
  `static Ret z_vt_Shape_Point_area(void* self) { return z_Point_area((z_Point*)self); }`。
- §7.4 按需：只为"被 `dyn` 使用"的接口（checker 记录 `Program.dyn_interfaces`）生成
  dyn typedef/vtable；未使用 `dyn` 的接口不产生 vtable 代码。

## 与 Drop 的关系（规范对齐，不做隐式析构）

规范 §4.2.5 明确："`defer` 是显式析构调用；**禁止隐式析构**（无 GC 终结器）"。
因此本 RFC **不实现**自动 Drop：资源释放必须显式 `defer x.drop();`。
本轮会补文档与测试证明：显式 drop 在作用域/错误传播路径上正确执行。
`dyn` 值不拥有对象，因此也不会触发析构。

## 范围

| 能力 | M2-5 |
|---|---|
| `dyn Interface` 类型、借用构造、方法间接调用、`?dyn` | ✅ |
| 接口一致性（缺失/错签名/多余方法/重复 impl/泛型方法限制） | ✅ |
| vtable 布局版本常量与文档 | ✅ |
| downcast / 类型断言 / `dyn` 作为返回值 ownership | ⛔ M3 |
| 对象所有权型 trait object（`Box<dyn T>`）、隐式 dimpl | ⛔ 规范禁止隐式 |
| 跨 ABI 稳定性承诺 | ⛔ v1 不承诺 ABI（§13.4.6），仅版本化布局 |

## 诊断

| 码 | 含义 |
|---|---|
| E0604（移除） | 原"dyn 不支持"占位，本 RFC 删除该拒绝路径 |
| E0704 | 同一 (interface, type) 重复 impl |
| E0705 | 无法构造 dyn：类型未实现接口 / 需借用（`&p`） |
| E0706 | 接口方法不能用于 dyn（`Self` 出现在参数/返回、泛型方法） |

## 实施计划

1. Lead：契约 v1.7（`types.ImplInfo/ImplMethod`、`InterfaceInfo.method_names`、
   `Program.impls/dyn_interfaces/implements/findImpl`）+ 本 RFC。
2. semantics：dyn 类型解析/coercion 规则/方法调用类型；填充 impls/dyn_interfaces；
   一致性诊断（E0704/E0705/E0706）+ 测试。
3. backend：dyn typedef、vtable/thunk 生成、coercion 与间接调用 lowering、`?dyn`、
   `@sizeOf`；`--emit-c` 验证。
4. stdlib：`tests/cases/dyn_dispatch.z` + 负向（E0705/E0704/E0706/E0202）+ examples。
5. Lead：集成、门禁、文档（`docs/language-abi.md`）、提交。

## 门禁

- `zig build test` 全绿；`tests/run.sh` 正/负向全绿且新增覆盖；
- `dyn` 静态分发与动态分发同一接口输出一致；未用 dyn 的接口不产 vtable；
- `@sizeOf(dyn Shape)` = 2×指针大小；生成 C 0 warning；
- 旧 M2 用例零回归。

---

## 实现记录（M2-5 落地）

- 契约 v1.7：`ImplInfo/ImplMethod`、`InterfaceInfo.method_names`（声明顺序）、
  `Program.impls/dyn_interfaces/implements/findImpl`。
- checker：`dyn I` 解析（记录按需 vtable、E0706 可用性校验）、`&T/&mut T → dyn I` coercion
  （具体值/未 impl → E0705）、dyn 方法调用按接口签名、一致性（E0202/E0704/E0706）；删除 E0604。
- codegen：`z_dyn_I` 胖指针、版本化 `z_vt_I`（槽位=声明序 + `vt_version`）、`z_vt_I_T` 实例与
  thunk、`(recv).vt->slotN((recv).ptr, ...)` 间接调用、`?dyn`、`@sizeOf(d)`；按需只处理
  `Program.dyn_interfaces` 中接口。
- `runtime/zrt.h`：`#define Z_VT_VERSION 1u`；布局文档见 `docs/language-abi.md`。
- stdlib：`tests/cases/dyn_dispatch.z`（静态/动态一致、dyn 参数/返回、`?dyn`、多 impl、显式 defer）、
  `examples/dyn_shapes.z`、负向 E0705×2/E0704/E0706/E0202。
- Drop：**不实现隐式析构**（规范 §4.2.5 明确禁止）；仅验证显式 `defer x.drop();`。
- 验收：正向 24/24、负向 31/31、`zig build test` 全绿、fmt 门禁升级（format→parse）。
- 已知限制：no downcast/`Box<dyn>`（M3）；`@sizeOf(dyn Shape)` 源码写法需 parser 支持类型参数
  （M3）；dyn 借用按语句级/绑定级近似（无 NLL）；`&mut Self` 经 dyn 的别名契约由用户保证。
