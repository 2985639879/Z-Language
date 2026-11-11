# Z 编译器自举（用 Z 重写编译器）路线图

> 目标（用户要求）：**编译器用 Z 重写**，让工具链不再依赖 Zig（不仅是 `zig build`，而是
> `z build` 时不再调用 `zig cc`）。

## 1. 现状（诚实盘点，2026-11-11）

| 组件 | 现在用什么写 | 行数 |
|---|---|---|
| 词法/语法分析 | **Zig**（`compiler/src/lexer.zig` 1109、`parser.zig` 5853） | ~7.0k |
| 语义检查（类型/所有权/借用/错误/泛型单态化/comptime） | **Zig**（`checker.zig`） | 14.1k |
| C99 代码生成 | **Zig**（`codegen_c.zig`） | 12.3k |
| 编排水位（文件/import/诊断/调用 `zig cc`） | **Zig**（`pipeline.zig`） | 1.9k |
| 其余工具（fmt/zui/pkg/doc/fix/coverage/edition/lint/ide/lsp） | **Zig** | ~20k |
| 运行时（HTTP/TLS/分配器/UI…） | **C**（`runtime/zrt.c|h`） | ~7k |
| 标准库 | **Z**（`std/`） | — |

`z build` 目前的最后一步是调用 **`zig cc`**（`compiler/src/pipeline.zig`）把生成的 C 与
`runtime/zrt.c` 编译成自包含 ELF。所以「打包出来的二进制仍在调用 zig」= 编译器自身是 Zig
写的 + 后端用 `zig cc`。**两者都要替换才算真正自举。**

## 2. 分阶段计划（每阶段都有可验证门禁）

### 阶段 A：Z 写的词法分析器 ✅ **已完成（M3-72）**
- 用 Z 实现 `compiler/src/lexer.zig` 的等价行为（关键字表、嵌套块注释、字符串/字符转义、
  数字后缀、多字符运算符）。
- **验收标准**：对 `std/` + `tests/cases/` 全量 `.z` 文件，Z 版与参考实现的 token 计数
  逐文件一致（口径：不计 newline 与注释）。
- 已交付配套工具：`z lex <file...>`（参考实现输出 `toks=<n> errors=<n>`），作为上述对齐的
  **判据来源**，已可用：
  ```
  $ ./zig-out/bin/z lex examples/hello.z tests/cases/chars.z
  examples/hello.z toks=24 errors=0
  tests/cases/chars.z toks=148 errors=0
  ```
- **状态：已完成**。`std/selflex.z`（用 Z 写的词法器）+ `selfhost/lex.z`（CLI）：
  - `tests/selfhost/run.sh` → **7/7**：**180 个语料文件**（`std/`、`std/algorithms/`、`examples/`、
    `tests/cases/`、`tests/negative/`）的 `toks=`/`errors=` 与参考实现**逐文件完全一致**，
    另有 5 个边界构造（嵌套块注释、未闭合字符串/注释、`\u{...}`/`\xNN`、数字后缀与多字符运算符）一致；
  - 过程中通过对照参考实现，纠正了三处**真实语义差异**：
    1. `42i32` / `0xFFu8` 这类「数字+字母后缀」在 Z 里**是错误**（E0103，无类型后缀，要写 `as i32`）；
    2. 未闭合字符串在**换行处**结束（不是吞到文件尾），仍计 1 个 token + 1 个错误；
    3. `\u{HEX}` 转义（1–6 位）与 `\xNN` 并存。
- 有效的 Z 写法（本阶段实测，供后续阶段复用）：可写参数用 `*mut T`；写字段用 `(*p).f = v`；
  同一函数内频繁访问的字段先取局部变量再写，避免借用冲突；`not` 代替 `!`。

### 阶段 B：Z 写的语法分析器 → AST（B1 ✅ / B2 ✅ 声明级）

**阶段 B 第 1 步：完整 token 流（M3-73）**
- `std/selflex.z` 新增 `dump_tokens(src)`：输出 `<tag> <line> <col> <offset> <len>` 的**完整
  token 流**（含 keyword/运算符/字面量/注释/newline 的精确 tag），与 `z lex --tokens` 同格式；
- `tests/selfhost/run.sh` → **9/9**，其中：
  - **109 个语料文件、644,625 行 token 流逐 token 完全一致**（tag 名 + line/col/offset/len）；
  - **UTF-8 列宽按码点**而不是字节计（含中文注释的文件列号一致）——这是对照参考实现发现的**第四个真实差异**；
- **阶段 B2 基础件已落地（M3-75）**：`std/selflex.z` 新增 `Tok` 结构 + `TAG_NAMES`（顺序与
  `token.zig` 的 `Tag` 枚举**完全一致**）+ `lex_into(src, out, cap, errs)` → 把源码切成
  **token 数组**（tag id + line/col/off/len，含 trivia），以及 `tag_id`/`tok_text`/`substr` 辅助。
  这是 Z 版 parser 的直接输入（此前只有打印形式的 dump）。
- **阶段 B2 判据工具已就绪（M3-74）**：新增 `z ast <file...>`，用**参考实现（Zig parser）**打印
  顶层声明 dump（`module=/unsafe=/imports=/fns=/structs=/enums=/consts=/ifaces=/impls=/errsets=`，
  外加每条 `import`/`fn`（参数个数 + 返回类型 shape）/`struct`（字段名 + 类型 shape）/`enum`/`const`），
  类型用递归 shape 表示：`named:i32`、`ptr:mut:named:u8`、`array:4:named:u8`、`slice:…`、
  `optional:…`、`errorunion:…`、`func/N->…`、`errorset:S:…`。真实输出例：
  ```
  examples/hello.z module=main unsafe=0 imports=1 fns=1 structs=0 …
  examples/hello.z import std.io as -
  examples/hello.z fn main params=0 ret=errorunion:named:void
  ```
  Z 版 parser 产出同一格式后即可 `diff` 对齐（下一步）。
- **顺带修掉两个真实 off-by-one**：`z lex --tokens` 与 `z ast` 最初都从错误的参数下标开始，
  导致**第一个文件被静默跳过**（两边都跳过 → 对比仍然"相等"）。修正后重新验证：
  109 个文件、**644,625 行** token 流完全一致（此前的 644,626 里少算了一个文件）。

#### 原计划（阶段 B 整体）
- 目标：Z 版 parser 产出与 `ast.zig` 契约一致的 AST（先用「与 Zig 版解析结果逐节点对比」
  的自测，再切主链路）。
- 规模估计：~6k 行 Z，需要 Z 侧先补齐「泛型 + 变体 + 指针运算」等自身表达力。

### 阶段 C：Z 写的语义检查器
- 最大的一块（14k 行 Zig → 预计 20k+ 行 Z）：类型推断、所有权/借用、错误集、泛型单态化、
  comptime。建议先把「诊断码 + 期望着行为」固化成测试语料（现有 `tests/negative/` 71 例即基础）。

### 阶段 D：替换 `zig cc`（后端自举的关键）
两条路线，建议按 D1 → D2：
- **D1：Z 写的 C 子集编译器**。`codegen_c` 产出的 C 高度规整（无预处理器宏、固定形态），
  因此只需支持「结构体/数组/指针/函数/if/while/switch/表达式 + 内置函数」子集，
  加一个 **ELF 写出器**（我们自己产静态可执行文件，不依赖 `ld`/`zig cc`）。
  这是最可行的第一步，预计 8–12k 行 Z。
- **D2：跳过 C**，直接从自研 IR 生成 x86-64 机器码 + ELF。性能更好、代码更多（预计 15k+ 行）。

### 阶段 E：切换与回退
- `z build --cc=self` 用 Z 后端；保留 `--cc=zig`（现状）作为对照与回退，直到自举版本的
  `run.sh`/`tests/tls13`/`benchmarks` 全部通过。

## 3. 已知阻塞点（Z 语言自身需要先补强）

自举过程中反复撞到这些（`docs/m1-language.md` §15.1 已记录部分）：
1. `*Struct` 参数里同时读写多个字段会触发借用冲突 → 需要「逐字段取局部变量」的写法；
2. `mut` 参数标注与指针写；`(*p)[i] = v` 一类写入曾静默失效（M3-47 已修）；
3. 无类型别名 / 无匿名结构体字面量 / 无 `u128` → 影响大整数与 AST 表达的简洁性；
4. 泛型单态化在自举规模下的编译时间与内存（当前 14k 行 checker 尚可，20k+ 需评估）。

## 4. 现在能做什么

```bash
./zig-out/bin/z lex std/*.z            # 参考词法器的 token 统计（自举对齐判据）
zig build && zig build test            # 现行 Zig 版编译器（唯一可用链路）
```

## 5. 结论

「用 Z 重写编译器」是**多阶段、以万行计**的工程。本轮已交付它的第一块判据工具
（`z lex`）与本文档的路线/门禁定义；后续按 A→B→C→D 推进，每阶段都以「与参考实现逐项
一致」+ 全量门禁绿为完成标准，绝不把半成品接进主链路。
