# Z 语言 ABI 与 vtable 布局（v1，M3-197）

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
| `dyn Container<i32>`（泛型 interface 实例） | `struct z_dyn_Container_i32 { void* ptr; const z_vt_Container_i32* vt; }`（每实例独立类型/vtable） |
| 用户聚合 `T` | `struct z_T { ... }`（字段顺序 = 声明顺序，无隐藏填充操控） |
| 泛型实例 `Box<i32>` | `struct z_g_Box_i32 { ... }`（mangled 实例类型） |
| comptime 值实例 `Buf<i32,4>` | `struct z_g_Buf_i32_4 { ... }`（值实参进入 mangled 键；`Buf<i32,4>`≠`Buf<i32,8>`） |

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
1.1 **泛型 interface 实例**：`interface Container<T>` 的每个实例（`Container$i32`/`Container$str`）
   有独立 vtable 类型与槽序（该实例方法声明序）；C 名 sanitize `$`→`_`：`z_vt_Container_i32`、
   `z_dyn_Container_i32`、impl thunk `z_vt_Container_i32_<Target>`；目标为泛型实例时
   thunk 调 `z_g_<Agg>_<args>_<method>`；未用于 `dyn` 的实例不产码。
2. 接收者统一为 `void* self`（指向具体对象）；thunk 负责转换为具体类型指针。
3. 方法返回/参数使用各自的值表示（见 §2），`self` 之后按声明顺序传参。
4. `dyn` 值不拥有对象（由 `&p`/`&mut p` 构造），因此**不调用析构**；§4.2.5 明确无隐式析构。
5. 未使用 `dyn` 的接口不生成 vtable/dyn 类型（§7.4 按需）。

## 3.1 运行时 extern API 与错误码段（v1）

编译产物静态链接 `runtime/zrt.c`；Z 侧经 `extern fn` 声明（集中放在 `std/obs_rt.z`、
`std/net.z`、`std/http.z` 等模块，避免重复声明 E0201）。错误码为负 `int64_t`/`int32_t`：

| 段 | 领域 | 码 |
|---|---|---|
| -4001..-4005 | 文件 IO | FILE_NOTFOUND / FILE_IO / FILE_DENIED / FILE_EXISTS / FILE_TOOBIG |
| -4006..-4009 | 网络客户端 | NET_RESOLVE / NET_CONNECT / NET_IO / NET_INVALID |
| -4010..-4013 | WebSocket | WS_PROTOCOL / WS_TOOBIG / WS_IO / WS_CLOSED |
| -4014..-4015 | TCP 服务端 | NET_LISTEN / NET_TIMEOUT |
| -4016..-4017 | 安全随机 | RAND_IO / RAND_INVALID |

- 错误名双向映射：`zrt_error_name(code)->zstr` / `zrt_error_code(str)->int64_t`；
  `zrt_panic` 只接受静态字符串（不分配、不格式化）。
- 新增 extern 必须同时更新 `runtime/zrt.h`、`runtime/README.md` 与本表；ABI 变更递增
  `Z_VT_VERSION`（仅 vtable 相关）或记录到 `docs/compliance-report.md`。
- 静态槽：`zrt_static_slot_get/set(slot i32)`（0..15 进程级 u64），用于 `std.log/metrics/trace`
  等无分配状态；并发使用方需自行加锁。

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
