# Z M1 语言参考（可执行子集）

> 本文是 M1 的**实现契约**：lexer/parser/checker/codegen/stdlib/测试全部以本文为准。
> 与 [`language-spec/Z-Language-Spec-v8.0.md`](../language-spec/Z-Language-Spec-v8.0.md)
> 冲突时，规范优先；本文只是把 v8.0 中 M1 落地的部分**具体化**，未列入的能力一律
> 为「M1 不支持」（见 §14），必须报诊断而不是静默忽略。
>
> **M1.1 语法修订**：语句以 `;` 终止（RFC-0001 / ADR-0004）。换行是纯排版 trivia，
> 不做自动分号插入（ASI）。所有示例与迁移后的源码均使用 `;`。

### comptime 块表达式（M3-15，RFC-0004）

```z
const N: usize = comptime {
    let a = 3;
    let b = 4;
    a * a + b * b        // 块尾表达式 = 编译期结果（25）
};

fn main() -> i32 {
    let x: i32 = comptime { 1 + 2 * 3 };
    return x;
}
```

- 支持：int/bool/char 字面量、`let`/`const`/`var`（含 `+=` 等复合赋值）、一元 `-`/`not`/`~`、
  `+ - * / %`、比较、`and`/`or` 短路、位运算/移位、`if` 表达式、`while`、嵌套块、块尾值。
- **步数预算 100_000**，超限 E0511；不支持表达式（函数调用/字符串/指针/数组/unsafe/try 等）E0512；
  期望 float/str 上下文 E0202；结果仅标量（bool 或整数，默认 i64/期望整数类型）。
- 已支持（M3 系列）：外层 `const` 引用、纯标量 comptime 函数调用、整数数组（含 `while` 填表）、
  反射内置（见下表）、越界/预算诊断。
- 限制（M4）：无 comptime 生成类型/函数（codegen 级代码生成）、无 `break`/`continue`/`return`、
  i128 中间表示不模拟目标类型溢出。

### 5.3.1 编译期反射内置（comptime）

| 内置 | 返回 | 说明 |
|---|---|---|
| `@sizeOf(T)` / `@alignOf(T)` | usize | 类型大小/对齐（保守 ABI 布局） |
| `@fieldCount(T)` | usize | 结构体/class 字段数 |
| `@typeKind(T)` | u8 | 0 整数 / 1 float / 2 bool / 3 char / 4 str / 5 结构体 / 6 枚举 / 7 数组 / 8 指针·函数 / 9 接口·dyn / 10 其它 |
| `@typeName(T)` | str | 类型名文本 |
| `@fieldName(T, i)` / `@variantName(T, i)` | str | 第 i 个字段名 / 枚举变体名 |
| `@fieldTypeName(T, i)` | str | **第 i 个字段的类型名**（M3-69 新增） |
| `@fieldTypeKind(T, i)` | u8 | **第 i 个字段的类型种类码**（与 `@typeKind` 同一套编码，M3-69 新增） |

全部在 `comptime { ... }` 内求值；越界与非聚合类型会给出明确诊断（不静默返回 0）。

### 错误 payload（M3-11，RFC-0003）

```z
error FileError {
    not_found: i32      // payload 变体（ABI 标量：i32/i64/u32/u64/usize/bool）
    denied              // 无 payload
}

fn open() -> FileError!i32 {
    return error.not_found(42);
}

fn main() -> i32 {
    let v = open() catch |err| {
        return match err {
            .not_found(code) => { code },   // code: i32
            .denied => { -1 },
        }
    };
    return v;
}
```

- payload 由 16B 内部槽携带；`try` 传播保留 payload；**`!void`/`Set!void` 联合同样带槽（M3-12），
  void 返回函数 try 传播不丢失**；payload 类型 i32/i64/u32/u64/usize/bool/str（str 为借用视图，
  无所有权）；float/char/聚合 payload E0606（M4）。

## 1. 编译单元

```z
module main;               // 模块声明以 `;` 结尾（可省略，默认取文件名）

import std.io;             // `import <模块>;` 解析为 <root>/std/io.z
import std.text as txt;    // 别名

// ... 顶层声明
```

- 一个 `.z` 文件 = 一个 module；`import a.b` → 文件 `<root>/std/a/b.z`（M1 只支持
  `std.*`；M2 支持项目内相对 import）。
- 顶层声明：`fn` / `struct` / `class` / `enum` / `interface` / `impl` / `const`。
- `pub` 前缀导出；默认私有。
- `module`、`import`、`const` 以 `;` 结尾；`fn`/`struct`/`class`/`enum`/`interface`/`impl`
  以它们的 `}` 结束，不需要 `;`。

## 2. 词法

- 行注释 `//`、文档注释 `///`、块注释 `/* ... */`（可嵌套）。
- **语句以 `;` 终止**；换行在 `()`、`[]`、`<>`、`{}` 内都是 trivia。
  - 一行可写多条语句（`f(); g();`），一条语句也可跨多行（在括号/花括号内）。
  - **没有自动分号插入**：漏写 `;` 是编译错误 `E0104`，不会靠换行猜测。
- 字面量：十进制/十六进制 `0x`/二进制 `0b`/八进制 `0o` 整数，可带 `_`；
  浮点 `1.5`、`1e9`；`true`/`false`；`null`；`'c'`；`"..."`（支持 `\n \t \\ \" \0 \xNN \u{...}`）。
- 标识符 `[A-Za-z_][A-Za-z0-9_]*`；关键字见 `token.zig`。

## 3. 类型

| 写法 | 含义 |
|---|---|
| `i8 i16 i32 i64 isize u8 u16 u32 u64 usize` | 整数 |
| `f32 f64` | 浮点 |
| `bool` `char` `void` | 基础 |
| `str` | `[]const u8` 的别名，字符串字面量类型 |
| `[]T` | 切片（`T` 为 `u8` 时即字节切片） |
| `[N]T` | 定长数组；`[_]T` 仅用于字面量/初始化时长度推断 |
| `[*]T` | 多项指针（仅 `unsafe` 上下文） |
| `&T` / `&mut T` | 共享/独占借用 |
| `*T` / `*mut T` | 裸指针（仅 `unsafe` 上下文） |
| `?T` | 可空 |
| `!T` | 错误联合（推断错误集）；`!void` 合法 |
| `Set!T` | 具体错误集联合（RFC-0002）；`Set!void` 合法 |
| `Name` / `Name<T,...>` | 用户类型 |
| `fn (A, B) -> C` | 函数类型（仅字段/参数，不支持闭包） |

`isize`/`usize` 在 C 后端映射 `ptrdiff_t`/`size_t`。

## 4. 声明

```z
// 函数：块体，不需要结尾 `;`
fn add(a: i32, b: i32) -> i32 {
    return a + b;
}

// pub + 文档注释
/// 返回最大值
pub fn find_max<T: Ordered>(items: []T) -> ?T {
    if (@len(items) == 0) {
        return null;
    }
    var best = items[0];
    for item in items[1..] {
        if (item > best) {
            best = item;
        }
    }
    return best;
}

// 可变参数：调用点必须传左值
fn bump(mut x: i32) -> i32 {
    x = x + 1;
    return x;
}

// extern（C ABI，M1 仅允许出现在 std 模块）：无函数体，必须 `;`
extern fn strlen(s: str) -> usize;

// 结构体：字段一行一个（逗号分隔也接受），方法在体内
struct Point {
    x: f64
    y: f64

    fn norm(self: &Point) -> f64 {
        return self.x * self.x + self.y * self.y;
    }
    fn move_by(self: &mut Point, dx: f64, dy: f64) -> void {
        self.x = self.x + dx;
        self.y = self.y + dy;
    }
}

// 类：同 struct，但默认非 Copy（移动语义）、可有显式析构方法 drop
class Buffer {
    ptr: [*]u8
    len: usize

    fn drop(self: &mut Buffer) -> void {
        mem.heap_free(self.ptr, self.len);
    }
}

// 枚举：变体逗号分隔（换行亦可），尾逗号允许
enum Op { add, sub, number(i32) }

// 接口（M1 仅静态分发）：方法签名以 `;` 结尾
interface Shape {
    fn area(self: &Self) -> f64;
}

impl Shape for Point {
    fn area(self: &Point) -> f64 {
        return self.x * self.y;
    }
}

// 常量：`;` 结尾
const MAX: usize = 1024;
```

- 方法**静态分发**：`p.area()` 在编译期按 `p` 的静态类型解析（零 vtable，§4.4.1）。
- **动态分发（M2-5，RFC-0006）**：需要运行时多态时显式使用 `dyn Interface`：

```z
interface Shape {
    fn area(self: &Self) -> f64;
    fn scale(self: &mut Self, k: f64) -> void;
}

impl Shape for Point {
    fn area(self: &Point) -> f64 { return self.x * self.y; }
    fn scale(self: &mut Point, k: f64) -> void { self.x = self.x * k; }
}

fn total(s: dyn Shape) -> f64 {
    return s.area();
}

fn main() -> !void {
    var p = Point { x: 3.0, y: 4.0 };
    let d: dyn Shape = &p;       // dyn 只能由借用构造（&p / &mut p）
    io.print_float(d.area());    // 经 vtable 间接调用
    let sum = total(&p);         // dyn 作参数
    let mut q = Point { x: 1.0, y: 2.0 };
    let dm: dyn Shape = &mut q;  // &mut 构造（借用区间按绑定级近似）
    dm.scale(2.0);
}
```

  - `dyn Shape` 是 **2 字胖指针** `{void* ptr; const z_vt_Shape* vt;}`，不拥有对象、
    不引入隐藏分配；只能由 `&T`/`&mut T`（`T: impl Shape`）构造，具体值直接赋 dyn 报 `E0705`。
  - vtable 槽位 = 接口方法**声明顺序**，布局版本 `Z_VT_VERSION = 1`（[`language-abi.md`](language-abi.md)）；
    未使用 `dyn` 的接口不生成 vtable（§7.4）。
  - 限制：无 downcast / `Box<dyn T>`（M3）；`Self` 出现在接收者以外的参数/返回或泛型方法 →
    `E0706`；`@sizeOf(dyn Shape)` 的真实源码写法暂未支持（可写成 `@sizeOf(d)`，M3 补）。
  - 借用近似：`dyn` 借用按**绑定级/语句级**（无 NLL），`&mut` 借用存活到作用域结束，
    同一作用域内再借用同一对象会报 `E0303`。
- `Self` 在 `interface`/`impl` 中表示实现类型。

## 4.5 泛型（M2-2 / M2-3 / M2-6，RFC-0004 / RFC-0005 / RFC-0007）

```z
fn identity<T>(x: T) -> T {
    return x;
}

fn find_max<T: Ordered>(items: []T) -> ?T {
    if (@len(items) == 0) {
        return null;
    }
    var best = items[0];
    for item in items[1..] {
        if (item > best) {
            best = item;
        }
    }
    return best;
}

let a = identity(7);            // 实例化 identity$i32
let b = identity("hi");         // 实例化 identity$str
let m = find_max(nums[0..]);    // 实例化 find_max$i32
```

规则（M2-2）：

1. **编译期单态化**：每个 `(泛型函数, 具体类型实参列表)` 组合生成一份专用代码，
   无运行时类型信息/装箱/vtable；等价实例化**去重**（同类型组合只生成一份）。
2. 类型实参由调用实参推断；无法推断报 `E0502`；约束不满足报 `E0501`。
3. 递归/嵌套实例化允许；单态化深度上限 64，超限报 `E0509`（附实例化链）。
4. 整数字面量传给泛型参数时按 `i32` 归一化（M1 规则继承）：需要 `i64`/`u64` 实例化时
   显式注解局部变量（`let big: i64 = ...;`）或显式 `as` 转换。
5. C 符号命名：实例化函数使用 `z_g_<mangled>` 前缀，与用户函数命名空间隔离，
   并对 sanitize 撞名确定性加后缀；v1 不承诺稳定 ABI（§13.4.6）。
6. 显式类型实参（turbofish）与泛型方法见 §4.5.2；泛型函数作值仍 `E0500`（函数值 M3）。
7. 单态化预算与代码体积门禁（§5.4.2）在 M3 接入；当前以去重正确性 + 实例数量记录为准。

### 4.5.1 泛型聚合与泛型 enum（M2-3，RFC-0005）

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

    fn swap(self: &mut Pair<A, B>) -> Pair<B, A> {
        return Pair { first: self.second, second: self.first };
    }
}

enum Maybe<T> {
    none,
    some(T),
}

fn main() -> !void {
    var b: Box<i32> = Box { value: 7 };       // 类型实参由标注给出
    b.set(42);
    var p: Pair<i32, str> = Pair { first: 1, second: "x" };
    let q = p.swap();                          // Pair<str, i32>
    let m: Maybe<str> = .some("hi");
}
```

规则：

1. 实例化点在**类型出现的位置**（标注/参数/返回/字段/`as` 目标）；结构体初始化可省略类型实参
   （`Box { value: 7 }`），由期望类型解析；无上下文 → `E0502`（提示标注类型）。
2. 方法随聚合实例化（`Box$i32.get`），方法体内 `T` 全部替换；方法调用静态分派。
3. 泛型 enum 可声明（`enum Maybe<T>`），字面量 `.some(x)`/`.none` 与 `match` 由期望类型解析实例。
4. 嵌套实例化（`Box<Box<i32>>`）与泛型函数/聚合混用（`fn make_box<T>(v: T) -> Box<T>`）支持；
   等价实例去重。
5. C 符号：实例类型 `z_g_<mangled>`（`z_g_Box_i32`）；实例方法 `z_g_Box_i32_get`。
6. 显式类型实参与泛型方法见 §4.5.2；`comptime N` 值参数见 §4.5.4；泛型 interface/impl 与
   `dyn Container<T>` 见 §4.5.5。

### 4.5.2 显式类型实参与泛型方法（M2-6，RFC-0007）

```z
fn make<T>() -> ?T { ... }

let a = make<i32>();                 // turbofish：显式类型实参
let b = find_max<i32>(items);        // 显式优先；与推断调用去重为同一实例
let boxed = Box<i32> { value: 7 };   // 显式实例化 struct init（可无期望类型上下文）
let p = Pair<str, i32> { first: "x", second: 1 };

let n = @sizeOf(i32);                // 4
let d = @sizeOf(dyn Shape);          // 16（胖指针）
let arr = @sizeOf([16]i32);          // 64
```

```z
struct Box<T> {
    value: T

    // 方法自身类型参数（M2-6）：U 在调用点推断或显式指定
    fn with<U>(self: &Box<T>, other: U) -> Pair<T, U> {
        return Pair { first: self.value, second: other };
    }
}

let p1 = b.with("x");                // 推断 U = str
let p2 = b.with<i64>(5);             // 显式 U = i64
```

规则：

1. **turbofish** `callee<T1, T2>(args)`：`<` 必须与 callee **词法相邻**、`>` 后紧跟 `(`；
   否则按比较运算解析（`a < b` 不受影响）。类型实参个数必须等于泛型参数个数（E0500），
   约束按显式实参检查（E0501）。M2-6 采用"全显式或全推断"，部分显式 → E0500。
2. **显式 struct init** `Type<T> { ... }`：显式类型优先于期望类型；与期望类型不兼容 → E0202；
   无显式且无期望 → E0502。左侧仅支持裸类型名（`ns.Type<T>{...}` M2-7）。
3. **`@sizeOf(Type)`**：实参按**类型**解析（`i32`/`Point`/`dyn Shape`/`[16]i32`/`[]u8`/`?T`/`E!T`）；
   `@sizeOf(expr)` 表达式形式仍兼容（裸标识符按类型优先解释，注意与变量名冲突的写法需加括号/临时变量）。
4. **泛型方法**：键 `<agg-mangled>.<method>$<typeargs>`（如 `Box$i32.with$str`）；实例化/去重/
   E0509 深度与泛型函数一致；方法体内部的类型参数全部替换；`dyn` 调用泛型方法 → E0706；
   泛型方法作值 → E0500。
5. 仍不支持：函数值/闭包作类型实参（M3）；泛型 interface 与 `comptime N` 已支持（§4.5.4/§4.5.5）。

### 4.5.3 单态化预算与代码体积门禁（M2-7，§5.4）

- **实例统计**：`z build --stats` 输出 `monomorph: funcs=N aggregates=M methods=K total=T`
  （去重后的实例数，含 `C lines`/`C bytes`）。
- **预算**：每个编译单元的单态化实例总数受 `monomorph_budget` 限制，优先级
  CLI `--monomorph-budget N` > 项目清单 `z.pkg` 的 `[compiler] monomorph_budget = N` > 默认 **256**；
  超限 → 编译失败 `E0510`（提示提高预算、使用 `dyn` 或拆分泛型代码）。
- **代码体积门禁**：`benchmarks/code_size/` 对固定程序集比较二进制体积与已提交 baseline：
  ≤5% OK；>5% 触发评审（CI exit 1，REVIEW）；>10% 阻断（BLOCK）；基线更新必须
  `--update-baseline` + 人工评审（工具链升级时重新基线化）。
- 等价实例去重（§5.4.3）由 mangled 键保证：`f<i32>(x)` 与推断调用共享同一实例。

### 4.5.4 `comptime` 值参数（M2-19，RFC-0015）

```z
struct Buf<T, comptime N: usize> {
    data: [N]T
    len: usize
}

fn first<T, comptime N: usize>(b: Buf<T, N>) -> T {
    return b.data[0];
}

let a = Buf<i32, 4> { data: [4]i32{1, 2, 3, 4}, len: 4 };
let b = Buf<i32, 8> { data: [8]i32{...}, len: 8 };
let x = first<i32, 4>(a);     // 值实参必须显式给出
```

- 声明：`comptime NAME: usize`（fn/struct/class/enum 泛型参数表）；`usize` 之外 → E0500。
- 实参：整数字面量（`Buf<i32, 4>`、`f<i32, 4>()`）；**不可推断**，省略 → E0500。
- `[N]T` 中 N 为 comptime 参数 → 实例化替换为 `[4]i32`；未知名字 → E0201；
  值实参给类型参数 / 类型实参给值参数 / int_lit 用作类型 → E0202。
- 实例键含值（`Buf$i32$4` ≠ `Buf$i32$8`），两实例独立 C 类型与 `@sizeOf`（24 vs 40 on x86_64）。
- 限制：值实参仅 usize 字面量且不可推断；方法自身 comptime 参数 = M3（泛型 interface 已支持，§4.5.5）。

### 4.5.5 泛型 interface / impl / dyn（M2-25，RFC-0019）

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

let c: dyn Container<i32> = &bi;    // 实例化 vtable
let n = c.get();                    // 7
```

- 声明：`interface Name<T, ...>`（类型 + comptime 值参数，复用 §4.5.4 分类规则）；无参 interface 不变。
- impl 头：`impl Container<i32> for Box<i32>`（两侧类型实参都支持；目标可为泛型聚合实例）。
- `dyn Container<i32>`：每个实例独立 vtable（槽位=该实例方法声明序），C 符号
  `z_dyn_Container_i32`/`z_vt_Container_i32`/thunk `z_vt_Container_i32_<Target>`；两实例互不冲突。
- 诊断：实例参数个数/种类 E0500/E0202；impl 缺方法/签名不匹配 E0202、未知方法 E0203；
  重复 impl E0704；未 impl 的 dyn 构造 E0705；Self 非接收者/泛型方法不可 dyn E0706。
- 限制：interface 方法自身类型参数/关联类型 = M3；泛型 base interface 直接无参使用 → E0500；
  impl 的 interface/target 目前限裸标识符；e2e 见 `tests/cases/generic_interfaces.z`（两 T 实例、
  static/dyn 一致、`@sizeOf(dyn ...)`=16、负向 4 组）。

## 5. 语句（全部以 `;` 结尾，block-like 除外）

```z
let x = 1;                 // 不可变，类型推断，`;` 必须
var y: i32 = 2;            // 可变
x = 3;                     // E0301：不可变赋值
y += 1;                    // 复合赋值：+= -= *= /= %= &= |= ^= <<= >>=
return expr;               // 或 return;
break;                     // 循环内
continue;                  // 循环内
defer expr;                // 作用域退出时逆序执行；M1 仅块作用域（循环体内禁止）
defer { expr; };           // 块形式：`defer { ... }` 不需要 `;`
```

block-like 语句（以 `}` 结束，不需要 `;`）：

```z
while (cond) {
    body();
}
for item in items {        // items: []T / [N]T / str
    body(item);
}
if (cond) {
    a();
} else if (other) {
    b();
} else {
    c();
}
if (maybe) |v| {           // 可空捕获
    use(v);
} else {
    fallback();
}
{                          // 裸块
    scoped();
}
try {                      // 块级 try：块内每个 !T 调用自动传播
    let data = load();
    parse(data);
}
unsafe {                   // 裸指针操作
    p.* = 1;
}
```

规则：

- `let`/`var`/赋值/表达式语句/`return`/`break`/`continue`/`defer expr` 必须以 `;` 结尾。
- `if`/`while`/`for`/`match`/裸块/`unsafe {}`/`try {}`/`defer {}` 作为语句时不需要 `;`；
  其后允许一个可选的 `;`（空语句），`z fmt` 会移除。
- **块的值** = 块内最后一个**不以 `;` 结尾**的表达式语句（tail expression）；带 `;`
  的表达式语句丢弃其值。block-like 表达式同样可作为 tail。
- `defer` 内的语句在 `return` / `try` 传播 / 块结束时都执行；逆序。
- 一处语句结束、下一处开始的判断只依赖 `;` 与 `}`，不依赖换行。

## 6. 表达式与优先级（从低到高）

```text
1  try / if / match / block / 字面量 / ident / self / .variant / Type{...} / @builtin(...)
2  后缀： f(...)  a[i]  a[l..r]  a.?  x.field  x as T
3  一元： -x  not x  ~x  &x  &mut x  *x
4  *  /  %
5  +  -
6  <<  >>
7  &            (位与)
8  ^
9  |
10 ==  !=  <  <=  >  >=
11 and
12 or
13 x orelse y
14 e catch |err| handler      // 后缀，绑定可选
```

- `try e` 为前缀，绑定比后缀紧：`try f(x).field` = `try (f(x).field)`。
- 块级 `try { ... }`：`try` 后紧跟 `{` 时按块级糖处理；块内每个返回 `!T` 的调用
  自动传播；**块内禁止就地 `catch`（E0602）**；`try ErrSet { ... }` 显式错误集留 M2。
- `match`：

```z
match value {
    .add => { return 1; }
    .number(n) => { return n; }
    else => { return 0; }
}
```
  模式：`.variant`、`.variant(bind)`、`ident`（绑定/else 等价）、整数字面量、`bool`、
  字符串、`_`、`else`。M1 要求 `match` 覆盖枚举时必须列出全部 variant 或带 `else`。
  分支体为块（不需要 `;`）或表达式（需要 `,` 分隔）。
- 结构体初始化：`Point { x: 1.0, y: 2.0 }`（字段逗号或换行分隔）。
- 数组字面量：`[3]i32{1, 2, 3}`、`[_]i32{1, 2, 3}`（长度推断）。
- 枚举：`.add`、`.number(3)`；类型由上下文推断。
- 可空：`x orelse d`、`x.?`（空则 panic）、`if (x) |v| {...}`。禁止隐式解包。
- 错误联合：`!T` 值只能被 `try`、`catch`、或整体 `match` 消费；否则 E0601。
- 类型转换：`expr as T`（数值间允许；指针/整数间需 `unsafe`）。

## 7. 内置函数（`@` 前缀）

| 内置 | 签名 | 说明 |
|---|---|---|
| `@print` | `(str) -> void` | 写 stdout（无分配） |
| `@println` | `(str) -> void` | 写 stdout + `\n` |
| `@print_i` | `(i64) -> void` | 十进制整数 |
| `@print_u` | `(u64) -> void` | |
| `@print_f` | `(f64) -> void` | |
| `@print_b` | `(bool) -> void` | `true`/`false` |
| `@print_ch` | `(char) -> void` | |
| `@alloc` | `(usize) -> ![*]u8` | 按 16 字节对齐 |
| `@free` | `([*]u8, usize) -> void` | |
| `@panic` | `(str) -> void` | 不返回；不分配、不格式化（§8.4.3） |
| `@len` | `([]T) -> usize` | |
| `@sizeOf` | `(T) -> usize` | 编译期；实参是**类型**（`@sizeOf(i32)`、`@sizeOf(dyn Shape)`、`@sizeOf([16]i32)`），表达式形式兼容 |
| `@exit` | `(i32) -> void` | |

## 8. 错误处理 M1 规则

1. 可能失败必须 `!T`；不得哨兵值。
2. 每个 `!T` 调用必须被 `try` / `catch` / `match` 覆盖，否则 `E0601`。
3. 空 `catch` 吞错 → `E0603`。
4. `catch |err|` 绑定可用；handler 中 `return err;` 合法（`err` 类型为错误）。
5. 错误名全局唯一、按名字 intern 成 `u32`；M1 不做具体错误集（M2）。
6. 纯计算函数不得返回 `!T`（语义检查警告 `L0004`，M2，不阻断）。

## 8.5 具体错误集（M2-1，RFC-0002）

```z
error FileError {
    not_found
    permission_denied
}

fn read(path: str) -> FileError!i32 {
    if (path.len == 0) {
        return error.not_found;        // 必须属于 FileError，否则 E0606
    }
    return 42;
}

fn main() -> !void {
    let v = read("") catch |err| {
        match err {                    // 具体集：必须穷尽全部变体或带 else
            .not_found => {
                io.println("not found");
                return;
            }
            .permission_denied => {
                io.println("denied");
                return;
            }
        }
    };
}
```

规则：

1. 顶层 `error Name { variant, ... }` 声明错误集；变体逗号或换行分隔、无 payload（payload 属 RFC-0003）；
   名字/变体全局唯一（跨集合重复变体 → `E0607`）。
2. `Set!T` 是**精确契约**：函数体内 `return error.X;` 要求 `X ∈ Set`（`E0606`）；
   `try f()` / `return f()` / `catch |e| { return e; }` 要求 `errors(f) ⊆ Set`（`E0606`，列出缺失变体）；
   调用推断 `!T` 函数按 any 放宽（M2-1 过渡，M2.2 收紧）。
3. `!T`（推断）保持 M1 语义：错误集视为 any。
4. `match err`（err 为错误值）：具体集必须穷尽全部变体或带 `else`，否则 `E0608`（列出缺失）；
   any 错误值必须带 `else`，否则 `E0608`。
5. `Set!T` 与 `!T` 的 C ABI 相同（`uint32_t` 错误码，0 = ok）：错误码全局唯一、确定性分配；
   穷尽 match 生成的比较链末尾带 `zrt_panic` 保护（零分配静态消息）。
6. 变体名全局唯一 ⇒ 非空集合之间的**真子集**传播不存在；同集合传播与空集收窄合法（M2-1 取舍）。

## 9. 可空规则

1. `?T` 必须显式处理：`if (x) |v| { ... }`、`x orelse d`、`x.?`。
2. `null` 只能赋给 `?T`；`T` → `?T` 隐式提升允许。
3. `?T` → `T` 隐式转换是 `E0401`。

## 10. 所有权 / 借用（M1 近似）

1. `let` 绑定不可变；`var` 可变；函数参数默认不可变，`mut` 参数可变。
2. **Copy 类型**（按字节复制，可重复使用）：整数/浮点/bool/char/str/切片/裸指针/借用/
   `?T`(T 为 Copy)/`[N]T`(T 为 Copy)/全 Copy 的 `struct`。
   **非 Copy**：`class` 实例、含非 Copy 字段的 `struct`。
3. 非 Copy 值：赋值、传参、返回即**移动**；移动后原变量再用 → `E0302`。
4. 借用：`&x` 在作用域内借用（M1 实现为语句级活跃区间）；借用期间：
   - 不可移动 `x`、不可赋值 `x` → `E0303`；
   - 同一作用域内不能同时存在 `&mut x` 与其他对 `x` 的借用 → `E0303`。
5. `&mut T` 只能从 `var` 绑定得到 → `E0303`。
6. 裸指针 `*T`/`[*]T` 仅在 `unsafe` 上下文（文件顶部 `#![unsafe]` 或
   `unsafe { ... }` 块）可用，否则 `E0701`。

## 10.5 结构化并发（M2-9a，RFC-0009）

```z
scope {
    spawn worker(&counter, 100);   // 子任务；scope 结束前 join
    spawn worker(&counter, 100);
}
// 此处所有子任务已完成（或已取消退出）

detach background_job(&flag);      // 显式游离任务（唯一允许"发射后不管"的写法）

scope {
    spawn long_job(&flag);
    if (fail) {
        return error.boom;         // 取消其余任务 → join → 向外传播错误
    }
}
```

规则（M2-9a）：

1. `scope { ... }` 是 block-like 表达式，类型为 `void`（作值使用 → `E0714`）；支持嵌套。
2. `spawn f(args);` 只能出现在 `scope` 内（否则 `E0710`）；`f` 必须是可静态解析的命名函数
   （顶层函数/静态方法/泛型实例；函数值/闭包 → `E0713`）。参数在父任务求值并移动/复制进取，
   父侧随后再用非 Copy 值 → `E0302`。
3. 子任务失败（`!T` 返回）→ 记录首个错误并触发取消；scope 正常结束时向外传播该错误。
   外层函数不可失败时含失败 `spawn` 的 `scope` → `E0711`。
4. `detach f(args);` 任意位置；`f` 必须非失败且 `-> void`（否则 `E0712`），生命周期/错误处理
   由调用方负责。
5. **取消是协作式**：子任务在取消点 `std.concurrency.check_cancelled()` 观察 `.cancelled`
   并自行退出；scope 提前退出（return/错误传播）会先取消再 join；`defer` 清理在取消后仍执行。
6. 同步原语：`std.sync.AtomicI32/AtomicI64`（SeqCst）、`Mutex`/`Condvar`（显式
   `defer m.unlock();`，无隐式析构）；`std.concurrency.thread_id()`。
7. **v1 过渡实现**：每个 `spawn` = 一个 OS 线程（上限 256，超限返回错误码），非 §10.2 目标的
   异步 I/O + 线程池模型（M3 替换）；无 `Send/Sync` 静态检查。
8. 已知注意：`let a = new_atomic_i32(0); a.add(1);` 不会回写（`let` 局部共享借用会复制；
   原子变量请用 `var` 或通过 `&AtomicI32` 传递）；本语言无一元 `!` 运算符（用 `if (b) {} else {}`）。

### 10.5.1 有界通道与背压（M2-9b，RFC-0010）

```z
import std.channel;

var ch = channel_new<i32>(2) catch { return; };   // cap=2，有界
defer ch.free();

scope {
    spawn producer(ch, 0);      // 满时 send 阻塞（背压）
    spawn consumer(ch);         // 空时 recv 阻塞；cancel 后返回 .cancelled
}
```

- `Channel<T>`：`send/recv`（阻塞）、`try_send/try_recv`（`.would_block`）、`close`、
  `len/capacity`、`free`；容量 ≥1，**不提供无界通道**（§10.4.2）。
- **关闭语义**：`close` 后 `send` → `.closed`；`recv` 先排空缓冲再 `.closed`。
- **取消响应**：阻塞中的 `send/recv/select2` 在 scope 取消后返回 `.cancelled`
  （运行时 10ms 定时片轮询取消标志，延迟 ≤10ms）。
- **select2**：`select2_recv(a, b)` 显式优先级（先 a 后 b），返回 0/1；数据优先于关闭（RFC-0010）。
- **所有权**：`send` 按字节复制入通道（非 Copy 值在调用点移动）；`recv` 把所有权交给接收方；
  通道**不做元素 Drop**（§4.2.5），含堆所有权的消息类型需显式 `defer` 释放（M3 提供 Owned 消息类型）。
- `free` 为单所有者语义：必须所有生产者/消费者 join 之后调用。
- 错误集 `ChannelError { closed, cancelled, would_block, invalid }`；M2 错误变体名**全局唯一**，
  `std.concurrency.check_cancelled()` 使用推断错误集复用同一 `.cancelled` 变体（不重复声明）。

## 10.6 HTTP/1.1 服务端（M2-10，RFC-0011）

```z
import std.http;

fn handler(req: &http.Request, res: &mut http.Response) -> void {
    if (req.method() == "GET" and req.path() == "/") {
        res.text("hello, Z!");
        return;
    }
    res.status(404);
    res.text("not found");
}

fn main() -> !void {
    http.serve("127.0.0.1:8080", 4, handler) catch |e| { ... };
}
```

- `http.serve(addr, workers, handler)`：有界工作池（1..=64 worker，默认 4）+ 有界连接队列，
  阻塞直到 scope 取消或 SIGINT/SIGTERM 优雅停止；`spawn http.serve(...)` 可配合 scope。
- `Request`：`method/path/query/version_minor/header(name)->?str/body()->[]u8/param(name)->?str`；
  `Response`：`status(code)/header(k,v)/text(s)/bytes(b)`。
- `http.Router`：固定容量（8 路由/4 中间件），静态路径 + **末尾单段** `:name` 参数，method 匹配，
  404/405，中间件 `fn (&Request, &mut Response) -> bool` 返回 false 短路。
- HTTP/1.1：keep-alive（1.1 默认；每连接 ≤100 请求）、chunked 请求/响应、HEAD、自动
  Date/Server、请求限制（行 8K/头 32K/头数 100/body 1MiB → 400/431/413）、5s 读超时。
- 函数指针：`fn (A,B) -> C` 类型可作参数/字段/local/数组元素并间接调用；命名函数可作值传递
  （无闭包/无捕获，M3）。fn↔`*mut u8` 转换仅 `unsafe`（E0701 门禁），用于 C 回调 ctx。
- 限制：阻塞 pthread 池（非 §10.2 异步/C10K，M3）；无 TLS/HTTP2/流式 body；keep-alive 空闲 5s；
  Router 固定容量；无 HTML 模板/XSS 自动转义（M3）。
- WebSocket 服务端见 §10.10；FastCGI 见 §10.11；HTTP 客户端/网络见 §10.10。

## 10.10 网络客户端 / WebSocket / TCP（M2-21 / M2-24 / M2-26，RFC-0016 / RFC-0018 / RFC-0020）

```z
import std.net;
import std.http_client;
import std.ws;
import std.fastcgi;

// TCP 客户端（阻塞，5s 超时；错误码 -4006..-4009）
var s = net_connect("127.0.0.1", 8080) catch { ... };
_ = s.send(bytes) catch { ... };
let n = s.recv(buf, 4096) catch { ... };   // 0 = EOF
s.close();

// HTTP/1.1 客户端（原始响应字节写入调用方缓冲；`Connection: close`）
let n2 = http_get("127.0.0.1", 8080, "/", &resp[0], 8192) catch { ... };
let st = http_post_json("127.0.0.1", 8080, "/echo", "{\"k\":\"v\"}", &resp[0], 8192) catch { ... };

// WebSocket 服务端（handler 内升级 + 帧循环；std.http serve 回调）
fn ws_handler(req: &Request, res: &mut Response) -> bool {
    var conn = ws_upgrade(req, res) catch { return false; };
    var buf: [4096]u8 = undefined;
    let msg = conn.recv(&buf[0], 4096) catch { conn.close(1000); return true; };
    if (msg.opcode == 1) { conn.send_text(ws_view(&buf[0], msg.len)) catch { }; }
    conn.close(1000);
    return true;
}

// FastCGI 响应端（通用 TCP listen/accept；每连接在调用线程处理）
var l = fcgi_listen("127.0.0.1", 0) catch { ... };   // port 0 → l.port()
fcgi_serve(&l, fcgi_handler);                        // handler: fn (&Request, &mut Conn)
```

- 帧/记录语义：WS 服务端 unmasked 帧；客户端帧强制 mask、RSV/FIN/opcode/1MiB 校验，ping→pong、
  close echo、协议错误 1002/超长 1009；FCGI 1.0 记录 BEGIN_REQUEST+PARAMS+STDIN→STDOUT/END，
  body ≤1MiB，FCGI_KEEP_CONN 顺序复用。
- 错误码：NET_RESOLVE/CONNECT/IO/INVALID/LISTEN/TIMEOUT = -4006..-4009/-4014/-4015；
  WS_PROTOCOL/TOOBIG/IO/CLOSED = -4010..-4013。
- 限制：无 TLS/DNS 缓存/连接池/代理；WS 无客户端、分片重组、deflate、subprotocol；
  FCGI 无 multiplex/并发池（可用 scope/spawn 扩展）、params 仅 1 字节长度；全部阻塞 I/O（M3）。

## 10.11 OTLP 指标/trace 导出（M2-21 / M2-26，RFC-0016 / RFC-0020）

```z
import std.otlp;
import std.trace;

// 指标：counter sum + histogram → POST /v1/metrics
let st = otlp_export_metrics("127.0.0.1", 4318, "z-svc", &mut m, &json[0], 8192) catch { ... };
if (otlp_export_ok(st)) { ... }

// trace：64 条环形缓冲 span → POST /v1/traces（traceId 32hex、spanId 16hex、status 1/2）
trace_record_span("GET /ok", start_ns, end_ns, request_id, true);
let st2 = otlp_export_traces("127.0.0.1", 4318, "z-svc", &json[0], 8192) catch { ... };
if (otlp_export_traces_ok(st2)) { ... }
```

- 限制：仅 OTLP/HTTP JSON（无 protobuf/gRPC/TLS）；无父子 span/批量/重试/压缩/采样；
  span 环形缓冲未加锁（并发记录需调用方串行化）；只导出最近 64 条。

## 10.12 快照测试（M2-26，RFC-0020 §19.1.2）

```z
import std.test;

#[test]
fn renders_banner() {
    test_snapshot("banner", render_banner()) catch |e| { test_fail("snapshot", e); };
    test_snapshot_i64("count", 3) catch |e| { test_fail("snapshot", e); };
}
```

- 快照目录固定 `tests/snapshots/<name>.snap`（name 仅 `[A-Za-z0-9_.-]`，防穿越）；
  `Z_UPDATE_SNAPSHOTS=1` 写入；缺失/不匹配有明确错误与更新提示。
- 限制：纯文件比较（无 diff 渲染/自动接受策略）；快照文件需提交（M3 可加 diff/批量更新）。

## 10.7 可观测性（M2-11，RFC-0012）

```z
import std.log;
import std.metrics;
import std.trace;

log_set_level(LOG_LEVEL_INFO);
log_info("server started");                 // logfmt 到 stderr：ts=... level=info msg="..."
log_info_str("listen", "addr", "127.0.0.1:8080");

metrics_init();
metrics_counter_add(&mut m, "http_requests_total", 1);
metrics_histogram_observe(&mut m, "http_request_duration_ns", elapsed);
let text = metrics_render_prometheus(&mut m, buf);   // # TYPE / _bucket{le=...} / _count
```

- `std.log`：级别 trace/debug/info/warn/error（`log_set_level` 过滤）、logfmt 单行、
  `log_info_kv/log_info_str/log_info_req_path`、`log_audit`（强制、不可过滤）。
- `std.metrics`：固定 64 槽（counter/gauge/histogram + 8 指数 ns 桶）、Prometheus 文本渲染；
  进程级单例（runtime static slot + Mutex，M2 无顶层 `var` 全局）。
- `std.trace`：`trace_next_request_id()`（wall clock + random）、`trace_hex`、`trace_incoming_id(req)`
  （读 `x-request-id`）、`trace_span_begin/end`（时延入 histogram）。
- HTTP 集成见 `tests/observability/server_main.z`（每请求日志 + x-request-id + `/metrics`）；
  e2e `tests/observability/run.sh` 18 项 × 3 轮。
- 限制：无 labels/OTLP/文件 sink/日志轮转/动态采样；全局状态经 runtime static slot 单例。

## 10.8 测试框架（M2-12，RFC-0013）

```z
import std.test;

#[test]
fn adds() -> !void {
    test_expect_eq_i64(1 + 1, 2, "1+1");
}

#[should_panic]
fn errors() -> !void {
    test_expect_true(false, "boom");   // 断言失败 → error.assertion_failed → should_panic 通过
}

#[ignore]
fn not_yet() -> void {}

#[bench]
fn bench_work() -> void { /* 1000 次累加 */ }
```

```bash
z test tests/testing/sample.z              # #[test]；skip/FAIL/汇总
z test --filter pass tests/testing/sample.z
z test --bench --iters 100 tests/testing/sample.z   # bench <name> <ns/op>
```

- 属性：`#[test]`、`#[should_panic]`（fallible 返回错误才算通过）、`#[ignore]`、`#[bench]`；
  `#[test]`+`#[bench]` 同函数按 test 处理。
- `z test` CLI：`--bench`、`--filter <substr>`、`--iters N`；汇总行
  `test: N passed, M failed, K skipped` / `bench: N benches, M failed`；失败 exit 1。
- 断言库 `std.test`：`test_expect_true/eq_i64/eq_str/expect_err`、`test_for_all_i64(seed,iters,pred)`
  （确定性 PRNG，无 shrinking，M3）。
- 限制：无快照/mock/覆盖率/并行；bench 单端计时不设阈值；imported 模块测试不执行。

## 10.9 标准库扩展（M2-13，RFC-0014）

```z
import std.json;
import std.encoding;
import std.time;
import std.collections;
import std.fs;
import std.process;

var v = vec_new<i32>(4) catch { return; };      // Vec<T>（倍增，显式 free）
try v.push(42);

let doc = json_parse(&arena, "{\"k\":[1,2,3]}") catch { return; };
let buf: [256]u8 = undefined;
let n = json_render(doc, buf) catch { return; };
let iso = time_format_iso8601(0, buf) catch { return; };   // 1970-01-01T00:00:00Z

let encoded: [64]u8 = undefined;
let m = enc_hex_encode("hi", encoded);
let mut bytes: [64]u8 = undefined;
let k = enc_base64_decode("aGk=", bytes) catch { return; };

let r = rand_below(100);                         // 拒绝采样无偏
let i = proc_argc();                             // argv（main 捕获）
let home = proc_env("HOME");                     // ?str
let files = fs_read_file("data.txt") catch { return; };
```

- `std.collections`：`Vec<T>`（push/pop/get/set/size/capacity/as_ptr/free）、`StringBuilder`
  （append_str/i64/f64/bool/…/build）、`StrMap<V>`/`I64Map<V>`（线性查找，M3 换开放寻址）。
- `std.json`：RFC 8259 子集（`json_parse`/`json_render` + `json_get/at/as_*`，深度 128，
  `\uXXXX` 与代理对转 UTF-8，尾随内容报错）。
- `std.time`：`time_now_ns/time_wall_clock_ns/time_sleep_ns`、`Instant.elapsed_ns`、
  `time_civil_from_days`/`time_format_iso8601`（UTC，Hinnant 算法）。
- `std.encoding`：hex/base64（RFC 4648 + padding，解码非法报错 `EncError`）。
- `std.rand`：`rand_u64/rand_below/rand_i64/rand_shuffle_i64`（拒绝采样避免偏置）。
- `std.process`：`proc_argc/proc_arg/proc_env/proc_exit`（argv 在 main 入口捕获）。
- `std.fs`：`fs_exists/fs_size/fs_read_file/fs_write_file`（whole-file ≤16MiB，`FsError`）；
  无目录遍历/权限/符号链接/追加（M3）。
- 限制：JSON 数字 i64/f64（无任意精度）；f64 渲染 6 位小数；StrMap 线性查找；日志/指标见 §10.7。

## 11. 模块与可见性

- `import std.text as txt;` 后可用 `txt.find(...)`。
- 私有符号跨模块访问 → `E0205`（M1 仅别名路径检查）。

## 12. 一个完整 M1 程序（验收样例）

```z
module main;

import std.io;
import std.text;

struct Counter {
    value: i32

    fn add(self: &mut Counter, n: i32) -> void {
        self.value = self.value + n;
    }
}

fn safe_div(a: i32, b: i32) -> !i32 {
    if (b == 0) {
        return error.divide_by_zero;
    }
    return a / b;
}

fn main() -> !void {
    var c = Counter { value: 0 };
    c.add(1);
    c.add(2);
    io.print_int(c.value as i64);
    io.newline();

    let r = safe_div(10, 2) catch |e| {
        io.println("division failed");
        return;
    };
    io.print_int(r as i64);
    io.newline();

    let maybe = text.find("hello world", "wor");
    if (maybe) |idx| {
        io.print("found at ");
        io.print_int(idx as i64);
        io.newline();
    } else {
        io.println("not found");
    }
}
```

> `error.divide_by_zero`：错误值字面量语法，代码生成 intern 为全局错误码；
> `return error.NAME;` 只能在 `!T` 函数中。

## 13. C 后端语义约定（backend 必须实现）

1. `!T` → `{ uint32_t err; T val; }`（`!void` → `uint32_t`）；0 = ok；不分配、不展开。
2. `?T` → `{ bool has; T val; }`。
3. `str` → `{ const uint8_t* ptr; size_t len; }`；切片同理（可变用 `uint8_t*`）。
4. 每个 `!T` 调用的检查必须存在；ReleaseSafe 默认；边界/溢出检查不得被删除（§8.4）。
5. panic 路径零分配、零格式化：`zrt_panic(static_msg)`。
6. 生成代码必须可读（保留函数名/行注释），便于 `--emit-c` 审查与差分。

## 14. 当前明确不支持（必须报“未实现/不支持”，禁止静默忽略/降级）

| 能力 | 现状 |
|---|---|
| `comptime` 块/反射/编译期预算 | **已实现**：`comptime { ... }` 块（标量/字符串/整数数组）、反射内置 `@sizeOf/@alignOf/@fieldCount/@typeKind/@typeName/@fieldName/@variantName/@fieldTypeName/@fieldTypeKind`、步数预算 E0511；`comptime N` 值参数见 §4.5.4 |
| interface 方法自身类型参数、关联类型、泛型 impl 约束求解 | 未实现（E0500，M3） |
| 闭包/函数值捕获、函数值作类型实参 | 未实现（命名函数指针已支持） |
| 错误 payload（`E!T` 的具名 payload） | 未实现（RFC-0003） |
| `*const T`、slice 写穿、Drop 自动调用 | 未实现（显式 `defer x.drop()`） |
| `select` 语法、异步 I/O/epoll、C10K | 未实现（`select2_recv` 与阻塞池可用） |
| TLS、HTTP/2、WebSocket 客户端/分片/deflate、FastCGI multiplex | 未实现（M3） |
| `z fix/lsp/dap/profile/coverage/repl/self/doc`、覆盖率/mock/并行测试/fuzz | 未实现（M3–M4） |
| UI 运行时（Win32/macOS 渲染）、JIT/增量/热重载 | 未实现/超范围（M4） |
| Windows 注册表、WASM 后端、官方公共注册表 | 超范围 |

历史 M1 子集见 [`m1-report.md`](m1-report.md)；逐章节矩阵见 [`spec-compliance.md`](spec-compliance.md)。

## 15. 验收门禁（M2-27）

```bash
export PATH=/home/ZLanguage/.toolchain/bin:$PATH
zig build test                      # 1288 项单测，exit 0
sh tests/run.sh                     # 正向 55/55 + 负向 81/81
bash tests/{http,observability,testing,stdlib_extra,fastcgi,otlp,registry,ws,net}/run.sh
bash tests/pkg_run.sh               # 离线包管理 14/14
bash tools/fmt_check.sh             # 140 文件 canonical + 幂等 + parse 门禁
bash benchmarks/code_size/run.sh    # 体积门禁 PASS（A 行/B 二进制）
bash benchmarks/safety/run.sh       # 安全检查开销（exit 0；数据见 safety-checks）
bash benchmarks/text_search/run.sh  # 文本搜索基准
zig cc -std=c11 -O2 -Wall -Wextra -Werror -pthread runtime/zrt.c runtime/test_zrt_*.c  # 运行时自测
```

## 15.1 实现层面的已知限制与绕过方式（实测，M3-46 更新）

以下是**实现**层面的限制（非规范意图）。★ 标记的是本轮已修复项（保留说明以免误判）。

1. ~~**`len` 不能作为变量/参数名**~~ ★ **已澄清**：这是误判——真正原因见第 2 条（parser
   把 `if` 之后的语句吞进同一个表达式）。裸标识符 `len` 现在可正常使用。
2. ~~**「早返回 `if` + 直接把参数值存入裸指针」误报 E0202**~~ ★ **已修复（M3-46）**：
   根因在 parser——`if (c) { }` 之后的 `*(p + 0) = v;` 被当作 `(if …) * (p + 0) = v` 一个表达式
   继续解析，因此报出 `found 'void' and '*mut u8'` 且定位到 `if` 那一行。修复方式：
   parser 在产生 block-like 表达式（`if`/`match`/`unsafe{}`/`try{}`/`scope{}`/`comptime{}`/
   裸块）后置位 `block_expr_just_parsed`，所有二元运算符循环据此终止，语句边界恢复正确。
   回归用例：`tests/cases/if_then_ptr_store.z` 与 parser 两个单测。
3. ~~**`(*p)[i] = v`（通过 `*mut [N]T` 写数组元素）不生效**~~ ★ **已修复（M3-47）**：根因在 codegen——`*p` 没有被标记为 lvalue，数组下标写入因此被降级为对临时副本赋值。现在两种形态都正确写入。回归用例：`tests/cases/ptr_aggregate_store.z`。原始症状存档：
   ```z
   fn set_first(p: *mut [4]u8) -> void { (*p)[0] = 7; }  // 调用后数组仍是 0
   ```
   绕过：让函数**按值接收并返回** `[N]T`（见 `std/tls.z` 的 ChaCha20/AES 状态、
   `std/x25519.z` 的条件交换、`std/gui.z` 的 Node 字段）。注意 `(*p).field = v`（结构体字段）
   **是正常的**，只有「指针解引用后取数组下标」这一形态失效。
4. **`p[i] = v` 对 `p: *mut u8` 报 E0202**：必须写 `*(p + i) = v`。
5. **同一结构体的多个字段不能同时 `&mut` 借用**（E0303）：先算到局部变量，最后一次性组装结构体。
6. **结构体字段的数组长度必须是字面量**（不能用命名常量）；大缓冲改用运行期 `@alloc`。
7. **函数体内只能用 `let`**（`const` 仅限顶层）；`if` 表达式两分支类型必须一致（必要时显式 `as`）。
8. **没有 `@divTrunc`/`@rem`**：整数除法/取模用 `/`、`%`（对 `i32` 先转 `u32`）。
9. **`_ = expr;` 不是合法语句**：需绑定到具名变量。
10. **数组字面量必须给全每个元素**：`[N]u8{ 0 }` 非法，要写满 N 个。
11. **`scope { … }` 不能绑定到变量**（E0714，语义限制而非实现缺陷，见 diagnostics）。

## 16. 工作分配提示（给各 teammate）

- frontend：`token.zig` 已含全部 tag（含 `newline`/注释/`semicolon`）；按本文 §1–§6 出 AST。
- semantics：本文 §8–§11 + `types.zig` 契约；诊断码见 AGENTS.md §4。
- backend：本文 §13 + `pipeline.zig` 接口；运行时在 `runtime/`；import 需展开。
- stdlib：按本文 §12 写正/负向用例与 `std/`；验收门禁 §15。
- tooling：`z fmt` 按 §2/§5 风格（保留并输出 `;`）；`.zui` 按规范 §11.1。
