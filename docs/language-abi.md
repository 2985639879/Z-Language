# Z 语言 ABI 与 vtable 布局（v1，M2-5）

> 规范依据：§4.4.4（vtable 布局由项目定义并版本化；跨 ABI 边界的 `dyn` 必须显式声明兼容性）、
> §13.4.6（v1 不承诺稳定 ABI；跨版本 ABI 兼容需显式声明 `extern "z-abi-v1"`）。

## 1. 状态

- **v1 不承诺稳定 ABI**：C 符号名、结构体布局、vtable 槽序可在 minor 版本内变化；
  需要跨版本兼容的边界必须显式标注 `extern "z-abi-v1"`（M3 落地，当前仅规定命名与版本常量）。
- 本文件记录当前（v1）实现的布局事实，供调试/互操作与回归检查使用；
  任何改变都必须递增 `Z_VT_VERSION`（`runtime/zrt.h`）并更新本文件。

## 2. 值表示（C99 后端）

| Z 类型 | C 表示 |
|---|---|
| `str` / `[]const u8` | `struct zstr { const uint8_t* ptr; size_t len; }` |
| `[]T` / `[]mut T` | `struct zs_T { T* ptr; size_t len; }` |
| `[N]T` | `T d[N]`（嵌入） |
| `?T` | `struct zo_T { bool has; T val; }` |
| `!T` / `Set!T` | `struct ze_T { uint32_t err; T val; }`（`!void` 为裸 `uint32_t`；0 = ok） |
| `&T` / `&mut T` | `T*` |
| `*T` / `[*]T` | `T*`（仅 unsafe） |
| `dyn Iface` | `struct z_dyn_Iface { void* ptr; const z_vt_Iface* vt; }`（胖指针，2 字） |
| 用户聚合 `T` | `struct z_T { ... }`（字段顺序 = 声明顺序，无隐藏填充操控） |
| 泛型实例 `Box<i32>` | `struct z_g_Box_i32 { ... }`（mangled 实例类型） |

## 3. vtable 布局（`Z_VT_VERSION = 1`）

```c
/* 每接口一份；槽位顺序 = 接口方法声明顺序，永不重排 */
typedef struct z_vt_Shape {
    double (*slot0)(void* self);              /* area                 */
    void   (*slot1)(void* self, double k);    /* scale                */
    uint32_t vt_version;                      /* == Z_VT_VERSION      */
} z_vt_Shape;

/* 每个 impl 一份静态实例 + 每方法一个 thunk */
static double z_vt_Shape_Point_area(void* self) {
    return z_Point_area((z_Point*)self);
}
static const z_vt_Shape z_vt_Shape_Point = { z_vt_Shape_Point_area, ..., 1u };
```

规则：

1. `slotN` 的 `N` 是接口方法声明顺序下标（`InterfaceInfo.method_names`），**不得重排/删除**；
   新增方法是追加槽位并递增 `Z_VT_VERSION`。
2. 接收者统一为 `void* self`（指向具体对象）；thunk 负责转换为具体类型指针。
3. 方法返回/参数使用各自的值表示（见 §2），`self` 之后按声明顺序传参。
4. `dyn` 值不拥有对象（由 `&p`/`&mut p` 构造），因此**不调用析构**；§4.2.5 明确无隐式析构。
5. 未使用 `dyn` 的接口不生成 vtable/dyn 类型（§7.4 按需）。

## 4. 按需引用与体积

- vtable 只为 `Program.dyn_interfaces` 中记录的接口生成；impl 的 thunk 只为被 dyn 使用的接口生成
  （M2-5 实现：checker 记录 `dyn_interfaces`）。
- 二进制体积基准与"引用前/后/实际使用后"对比仍属 §7.4.3（M3）。

## 5. 跨版本兼容（未实现，明确标注）

- `extern "z-abi-v1"` 语法与跨 ABI 检查在 M3 实现；当前**不承诺**跨版本 C ABI。
- vtable 版本常量已就位（`Z_VT_VERSION`）；任何布局变更必须递增并写变更记录：

| 版本 | 日期 | 变更 |
|---|---|---|
| 1 | 2026-11-06 | 初始：声明顺序槽位、`void* self`、`vt_version` 尾字段 |
