# RFC-0003: 带 payload 的具体错误集（实现中，M3-11）

- 状态：**已实现（M3-11 标量 payload；M3-12 扩展 str payload + void 联合 payload 槽）**
- 关联规范：§6.1.5（错误 payload）、§6.6（错误收敛）、§10.7（错误上下文）
- 前置：RFC-0002（具体错误集 E0606/E0607/E0608）

## 1. 语法

```z
error FileError {
    not_found: i32          // 带 payload 的变体
    permission_denied       // 无 payload
    invalid_path: str       // 预留：str payload（M3-11 先不支持，报 E0606 说明）
}

fn open(which: i32) -> FileError!i32 {
    if (which == 1) {
        return error.not_found(42);
    }
    return 1;
}

fn main() -> i32 {
    let v = open(1) catch |err| {
        match err {
            .not_found(code) => { code },       // code: i32
            .permission_denied => { -2 },
        }
    };
    return v;
}
```

- 错误集声明变体可带 `: <Type>`；payload 类型限定为 **i32 / i64 / u32 / u64 / usize / bool**
  （M3-11 ABI：payload 以 16 字节槽携带，标量按值存放；`str`/聚合类型留 M4，报 E0606）。
- 构造：`error.variant(expr)`（必须恰好 1 个实参）；无 payload 变体不接受实参；
  带 payload 变体必须给实参（缺失 → E0606）。
- 匹配：`match err { .variant(binding) => ... }`；binding 类型 = 该变体 payload 类型；
  无 payload 变体带 binding 或不带均可（binding 为 void 不可用 → E0606）；
  未绑定 payload 的 `.variant` 仍合法（丢弃 payload）。
- 传播：`try` / `return error.X(p)` 必须保留 payload；具体集子集传播（FileError ⊆ any）保留。
- `catch |err|` 的 `err` 是错误值；对 `err` 做 match 时可读 payload（见 §2 后端表示）。

## 2. 表示（后端 ABI v1，内部）

- 错误联合 C 结构增加 payload 槽：`{ uint32_t err; uint8_t z_payload[16]; T val; }`（对齐 8）。
- 构造 `error.X(v)`：写 `err=code`、把 v 写入 payload 槽（标量按大小 memcpy/赋值；bool 0/1）。
- `match` 的 payload binding：从 payload 槽按变体 payload 类型读取；无 payload 变体 binding 为
  未初始化/void（语义禁止使用）。
- 编译器可在 `catch |e|` 后跟踪 `e` 的 payload 槽（同名局部）使 `match e` 读到；跨函数 `try`
  传播时复制整个 payload 槽。
- ABI 文档记录：payload 槽大小 16 字节，非稳定 ABI。

## 3. 诊断

- E0606：payload 类型不支持 / 构造实参个数不符 / 类型不匹配 / 无 payload 变体带 binding /
  带 payload 变体 match 未绑定（若绑定可省略则仅类型错误）。
- 复用 E0608 穷尽性（变体集合不变）。

## 4. 验收

- e2e `tests/cases/error_payload.z`：带/无 payload 构造、payload 匹配读取、try 传播保留 payload
  （多层调用）、具体集子集传播、无 payload 变体、payload 丢弃。
- 负向：E0606（类型不匹配/缺实参/多实参/str payload/无 payload 变体带 binding）≥5。
- fmt canonical；单测 parser/checker/codegen 各 ≥3；全部既有门禁不回归。

## 5. 实现记录（M3-11）

- parser：变体 `Name: Type`（任意 TypeRef 解析，checker 限制 ABI 标量）；`error.Name(v)` 复用普通 call；
  `.variant(binding)` 复用既有 pattern。
- checker：payload TypeId 注册（i32/i64/u32/u64/usize/bool；其它 E0606「not supported … M4」）；
  构造实参个数/类型校验（E0606）；match/catch 绑定类型；无 payload 变体带 binding → E0606。
- codegen：非 void 错误联合 `{ uint32_t err; _Alignas(8) uint8_t z_payload[16]; T val; }`；
  `error.X(v)` 写槽、无 payload 清零、`try` 复制整槽、catch 局部 `z_ep[16]`、match binding memcpy 读槽。
- 证据：parser 136（+5）、checker 343（+7）、codegen 44（+6）、fmt 211（+4）；e2e
  `tests/cases/error_payload.z`（42/7/-2/-5/-3）、负向 5 条 E0606（类型不匹配/缺实参/多实参/
  不支持类型/无 payload 带 binding）；run.sh **30/30 + 57/57**。
- 限制（如实，M3-12 后）：payload 类型 = i32/i64/u32/u64/usize/bool/**str**（float/char/聚合 M4 E0606）；
  16B 槽；**str 为借用视图（无所有权/生命周期跟踪，用户保证）**；无 drop 语义；跨错误集同名变体
  payload 类型冲突 E0606；槽为非稳定内部 ABI；payload 跨 `zrt` 边界（scope leave 等）只保留 `.err`。

## 6. M3-12 扩展（void 联合 + str payload）

- ABI：`!void`/`Set!void` 联合也改为 `{ uint32_t err; _Alignas(8) uint8_t z_payload[16]; }`（`ze_void`），
  因此 payload 经 void 返回函数 `try` 传播不再丢失；`error.text("...")` 的 str 视图（16B）写入槽，
  match `.text(msg)` 读回。
- 适配：函数签名/原型、return error（统一 temp + err + 槽 memcpy）、try/块级 try 复制槽、
  catch `z_ep[16]`、match 读取、`.err` 判定、spawn thunk、无值 return fallback。
- 证据：checker **348**（+5）、codegen **50**（+6）、pipeline **447**（+11）；e2e
  `tests/cases/error_payload_void.z`（v1=5 / v2=boom→9 / v3=-1 / v4=0，str payload 打印）；
  run.sh **31/31 + 57/57**；e2e 负向 float payload E0606。
