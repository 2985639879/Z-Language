# Z M1 语言参考（可执行子集）

> 本文是 M1 的**实现契约**：lexer/parser/checker/codegen/stdlib/测试全部以本文为准。
> 与 [`language-spec/Z-Language-Spec-v8.0.md`](../language-spec/Z-Language-Spec-v8.0.md)
> 冲突时，规范优先；本文只是把 v8.0 中 M1 落地的部分**具体化**，未列入的能力一律
> 为「M1 不支持」（见 §14），必须报诊断而不是静默忽略。

## 1. 编译单元

```z
module main            // 可选，默认取文件名

import std.io          // 解析为 <root>/std/io.z
import std.text as txt // 别名

// ... 顶层声明
```

- 一个 `.z` 文件 = 一个 module；`import a.b` → 文件 `<root>/std/a/b.z`（M1 只支持
  `std.*`；M2 支持项目内相对 import）。
- 顶层声明：`fn` / `struct` / `class` / `enum` / `interface` / `impl` / `const`。
- `pub` 前缀导出；默认私有。

## 2. 词法

- 行注释 `//`、文档注释 `///`、块注释 `/* ... */`（可嵌套）。
- **换行是语句终止符**（Z 不用分号；`;` 也接受但 fmt 会移除）。
  - 圆括号 `()`、方括号 `[]`、类型参数 `<>` 内部换行是普通空白。
  - 表达式**不允许**跨行（除上述括号内）；需要拆行时加括号。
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
| `[*]T` | 多项指针（仅 `unsafe` 模块） |
| `&T` / `&mut T` | 共享/独占借用 |
| `*T` / `*mut T` | 裸指针（仅 `unsafe` 模块） |
| `?T` | 可空 |
| `!T` | 错误联合；`!void` 合法 |
| `Name` / `Name<T,...>` | 用户类型 |
| `fn (A, B) -> C` | 函数类型（仅字段/参数，不支持闭包） |

`isize`/`usize` 在 C 后端映射 `ptrdiff_t`/`size_t`。

## 4. 声明

```z
// 函数
fn add(a: i32, b: i32) -> i32 { return a + b }

// pub + 文档注释
/// 返回最大值
pub fn find_max<T: Ordered>(items: []T) -> ?T { ... }

// 可变参数：调用点必须传左值
fn bump(mut x: i32) -> i32 { x = x + 1; return x }

// extern（C ABI，M1 仅允许出现在 std 模块）
extern fn strlen(s: str) -> usize

// 结构体：字段 + 方法
struct Point {
    x: f64
    y: f64

    fn norm(self: &Point) -> f64 { return self.x * self.x + self.y * self.y }
    fn move_by(self: &mut Point, dx: f64, dy: f64) -> void { self.x = self.x + dx }
}

// 类：同 struct，但默认非 Copy（移动语义）、可有 Drop::drop
class Buffer {
    ptr: [*]u8
    len: usize
    fn drop(self: &mut Buffer) -> void { ... }   // 显式析构，defer buf.drop()
}

// 枚举
enum Op { add, sub, number(i32) }

// 接口（M1 仅静态分发）
interface Shape {
    fn area(self: &Self) -> f64
}

impl Shape for Point {
    fn area(self: &Point) -> f64 { return 0.0 }
}

// 常量
const MAX: usize = 1024
```

- 字段/枚举项用换行或逗号分隔，尾逗号允许。
- `Self` 在 `interface`/`impl` 中表示实现类型。
- M1 方法**静态分发**：`p.area()` 在编译期按 `p` 的静态类型解析；`dyn Shape`
  解析但报 `E0604`（M2 实现）。

## 5. 语句

```z
let x = 1              // 不可变，类型推断
var y: i32 = 2         // 可变
x = 3                  // E0301：不可变赋值
y += 1                 // 复合赋值：+= -= *= /= %= &= |= ^= <<= >>=
return expr            // 或 return
break / continue
defer stmt             // 作用域退出时逆序执行；M1 仅块作用域（循环体内禁止）
while (cond) { ... }
for item in items { ... }          // items: []T / [N]T / str
if (cond) { ... } else if (...) { ... } else { ... }
if (maybe) |v| { ... } else { ... } // 可空捕获
{ ... }                // 块语句
```

- 赋值是语句，不是表达式。
- 块的值 = 块内最后一个**表达式语句**（无分号/后无更多语句时）；值未被使用时丢弃。
  推荐显式 `return`。
- `defer` 内的语句在 `return`/`try` 传播/块结束时都执行；逆序。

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
    .add => { return 1 }
    .number(n) => { return n }
    else => { return 0 }
}
```
  模式：`.variant`、`.variant(bind)`、`ident`（绑定/else 等价）、整数字面量、`bool`、
  字符串、`_`、`else`。M1 要求 `match` 覆盖枚举时必须列出全部 variant 或带 `else`。
- 结构体初始化：`Point { x: 1.0, y: 2.0 }`（字段可换行）。
- 数组字面量：`[3]i32{1, 2, 3}`、`[_]i32{1, 2, 3}`（长度推断；元素类型必须可推断）。
- 枚举：`.add`、`.number(3)`；类型由上下文推断。
- 可空：`x orelse d`、`x.?`（空则 panic）、`if (x) |v| {...}`。禁止隐式解包。
- 错误联合：`!T` 值只能被 `try`、`catch`、或整体 `match` 消费；否则 E0601。
  `catch` 的 handler 必须是表达式或块。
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
| `@sizeOf` | `(T) -> usize` | 编译期 |
| `@exit` | `(i32) -> void` | |

## 8. 错误处理 M1 规则

1. 可能失败必须 `!T`；不得哨兵值。
2. 每个 `!T` 调用必须被 `try` / `catch` / `match` / `orelse`? （`orelse` 只用于可空）
   覆盖，否则 `E0601`。
3. 空 `catch` 吞错 → `E0603`。
4. `catch |err|` 绑定可用；handler 中 `return err` 合法（`err` 类型为错误）。
5. 错误名全局唯一、按名字 intern 成 `u32`；M1 不做具体错误集（M2）。
6. 纯计算函数不得返回 `!T`（语义检查警告 `L0004`，不阻断）。

## 9. 可空规则

1. `?T` 必须显式处理：`if (x) |v|`、`x orelse d`、`x.?`。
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
6. 裸指针 `*T`/`[*]T` 仅在 `unsafe` 模块/块可用（M1：文件顶部 `#![unsafe]` 或
   `unsafe { ... }` 块）。

## 11. 模块与可见性

- `import` 后在文件中可直接用 `模块名.符号`（M1 简化：仅 std）。
- 私有符号跨模块访问 → `E0205`。

## 12. 一个完整 M1 程序（验收样例）

```z
module main

import std.io
import std.text

struct Counter {
    value: i32
    fn add(self: &mut Counter, n: i32) -> void { self.value = self.value + n }
}

fn safe_div(a: i32, b: i32) -> !i32 {
    if (b == 0) {
        return error.divide_by_zero
    }
    return a / b
}

fn main() -> !void {
    var c = Counter { value: 0 }
    c.add(1)
    c.add(2)
    io.print_int(c.value as i64)
    io.newline()

    let r = safe_div(10, 2) catch |e| {
        io.println("division failed")
        return
    }
    io.print_int(r as i64)
    io.newline()

    let maybe = text.find("hello world", "wor")
    if (maybe) |idx| {
        io.print("found at ")
        io.print_int(idx as i64)
        io.newline()
    } else {
        io.println("not found")
    }
}
```

> `error.divide_by_zero`：错误值字面量语法（M1 需支持），代码生成 intern 为全局
> 错误码；`return error.NAME` 只能在 `!T` 函数中。

## 13. C 后端语义约定（backend 必须实现）

1. `!T` → `{ uint32_t err; T val; }`（`!void` → `uint32_t`）；0 = ok；不分配、不展开。
2. `?T` → `{ bool has; T val; }`。
3. `str` → `{ const uint8_t* ptr; size_t len; }`；切片同理（可变用 `uint8_t*`）。
4. 每个 `!T` 调用的检查必须存在；ReleaseSafe 默认；边界/溢出检查不得被删除（§8.4）。
5. panic 路径零分配、零格式化：`zrt_panic(static_msg)`。
6. 生成代码必须可读（保留函数名/行注释），便于 `--emit-c` 审查与差分。

## 14. M1 明确不支持（必须报“未实现”，禁止静默忽略/降级）

- `async`/`await`/`scope`/`detach`、通道、并发原语（§10）
- `dyn` 动态分发（解析后报错）
- `comptime` 块、编译期反射
- 具体错误集枚举（`FileError!void`）、错误 payload
- 闭包、lambda、表达式体 `on_*`
- 运算符重载、`Drop` 自动调用（M1 用显式 `defer x.drop()`）
- 泛型类型实例化的完整单态化（M1 先支持泛型函数的简单实例化，`List<T>` 视工时）
- `.zui` 只做解析/格式化/`emit-z`（UI 运行时不在 M1）
- 包管理 `z pkg`、`z fix`、LSP/DAP、REPL、增量编译、JIT（roadmap）
- 标准库范围仅 `std.io` / `std.text` / `std.mem` / `std.core` 的 M1 子集

## 15. 验收门禁（M1）

| 门禁 | 命令 | 判据 |
|---|---|---|
| 编译器单测 | `zig build test` | 全绿 |
| 正向用例 | `./z test tests/cases` | 全部 stdout 与 `.expected` 一致 |
| 负向用例 | `./z check tests/negative/*.z` | 退出码 1 且输出含预期诊断码 |
| 格式化 | `./z fmt --check examples` | 幂等、退出码 0 |
| 文本搜索基准 | `bash benchmarks/text_search/run.sh` | 输出 Z SIMD / 朴素 / libc 对比表 |

## 16. 工作分配提示（给各 teammate）

- frontend：`token.zig` 已含全部 tag（含 `newline`/注释）；按本文 §1–§6 出 AST。
- semantics：本文 §8–§11 + `types.zig` 契约；诊断码见 AGENTS.md §4。
- backend：本文 §13 + `pipeline.zig` 接口；运行时在 `runtime/`；import 需展开。
- stdlib：按本文 §12 写正/负向用例与 `std/`；验收门禁 §15。
- tooling：`z fmt` 按 §2/§5 风格；`.zui` 按规范 §11.1。
