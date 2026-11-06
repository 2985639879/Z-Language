# Z 工具链架构（M1）

> 规范依据：§1（产品目标）、§6（错误处理）、§7（Zig 引用与按需引用）、
> §8.3（编译器自身算法）、§9（内存）、§12（双后端）、§21（仓库结构）。
> 语言子集见 [`m1-language.md`](m1-language.md)。

## 1. 流水线

```text
            ┌─────────────── compiler/src ───────────────┐
 .z 源码 ──►│ lexer ─► parser ─► checker ─► codegen_c    │──► build/<stem>.c ──► zig cc ──► 二进制
            │  │        │          │           │         │
            │  └─ token ┴─ ast ────┴─ types ───┘         │
            └────────────────────────────────────────────┘
                     diagnostics (diag.zig) ──► stderr
```

- **单遍前端 + 独立语义阶段**：lexer 无状态回溯（DFA/SIMD 快路径），parser 递归下降
  带错误恢复（同步集：`newline` / `}` / EOF），checker 产出 `types.Program`
  （表达式类型、函数签名、聚合/枚举/接口布局、错误码表、泛型实例化列表），
  codegen 只读 Program + AST，不重新推断类型。
- **编译期按需（§7.4）**：只有被 `main` 可达的函数/类型进入 C 产物；`import` 的模块
  若未被触达，其声明不生成代码。所有平台专属声明仍必须通过 `z check`（不论是否被调用）。
- **无隐藏状态**：所有阶段显式传入 `std.mem.Allocator`（arena 贯穿单次编译），
  `checker`/`codegen` 不持有全局可变状态。

## 2. 模块契约（冻结层）

| 模块 | 职责 | 稳定性 |
|---|---|---|
| `token.zig` | 词法 tag/关键字表/Token 结构（含 `newline`、注释 trivia） | **冻结** |
| `ast.zig` | AST 节点 + 每个节点的 `span` + span 辅助函数 | **冻结** |
| `diag.zig` | `Span`/`Diagnostic`/`DiagBag`/`SourceFile`/渲染格式 | **冻结** |
| `types.zig` | 解析后类型（`Type`/`TypeCtx`）+ `Program` 侧表 | **冻结** |
| `main.zig` | CLI 参数解析与进程生命周期 | 稳定 |
| `lexer/parser/checker/codegen_c/pipeline/fmt/zui` | 实现层 | 演进 |

冻结层的变更必须由 Lead 审批并同步所有实现；这是防止并行开发漂移的核心机制。

## 3. 错误模型（§6）

- 语言不提供 `throw`；错误只经返回值传播：`!T` / `!void`。
- C 后端：`!T` → `{ uint32_t err; T val; }`，`!void` → `uint32_t`；0 = ok。
  返回即传值，**无分配、无栈展开**（§6.3）。
- 逐行 `try` 与块级 `try { ... }` 脱糖到**同一套传播逻辑**（§6.5.2 第 9 条：
  要求逐指令等价；M1 的验证方式是对两种写法生成的 C 做归一化 diff，
  见 `tests/` 的 try 等价性用例）。
- 检查器强制每个 `!T` 表达式被 `try`/`catch`/`match` 消费（E0601）；
  块级 try 内就地 `catch` 是 E0602；`catch` 吞错是 E0603。

## 4. 所有权与借用（§4，M1 近似）

- `Copy` 分类：基础类型、`str`/切片/裸指针/借用、全 Copy 聚合 → 按值复制；
  `class` 与含堆成员的聚合 → 移动语义。
- 移动后使用 E0302；借用期间移动/赋值 E0303；`&mut` 需 `var` 且排斥其他借用。
- M1 借用活跃区间按**语句级**近似（借用在下一条语句前结束），不做完整 NLL；
  负向测试覆盖"同语句内冲突"与"跨语句冲突"两类。M2 升级为基于 CFG 的借用检查。

## 5. 内存与分配（§9）

- 编译期：arena 分配器，一次编译一份 arena，结束时整体释放。
- 生成代码：`@alloc/@free` → 运行时 `malloc/free`（16 字节对齐）；热点路径推荐
  `std/mem.z` 的 Arena（Z 实现，批量分配/整体释放，§9.2）。
- 所有标准库 API 显式接收分配器，禁止隐藏全局分配器（§9.1）。

## 6. 安全默认与性能（§8.4）

- 默认 `-O ReleaseSafe` 等价：数组越界、整数溢出、`.?`/`orelse` 空检查全部保留，
  由生成代码显式实现（`zrt_panic` 冷路径、零分配、零格式化）。
- 禁止以性能为名移除检查（§8.4.4）；`ReleaseFast` 也必须保留语义检查，
  只是优化等级更高——**M1 不提供关闭检查的构建**。
- 文本搜索：运行时 `zrt_str_find_simd`（SSE2/AVX2 首尾字节扫描）对比 naive 与
  libc `strstr`，基准脚本 `benchmarks/text_search/run.sh` 输出可复现表格（§8.2）。

## 7. 与 Zig 的关系（§7）

- 宿主实现：编译器用 Zig 0.14.1（`adr/0001`），**A 级**源码级引用 Zig `std`
  的稳定子集，无 FFI 跳板。
- 运行时用 C 实现，经 `zig cc` 静态编译进同一二进制：等价 A 级静态集成，
  无运行时桥接开销。
- Zig 原生库类型不得泄漏到 Z 公共 API（§7.3）：`runtime/zrt.h` 是编译期内部契约，
  Z 标准库以 `.z` 封装后导出。

## 8. 后端演进（§12）

- M1：C99 后端（`adr/0002`），AOT、静态自包含。
- M2：`.zui` 编译期转换 + headless UI IR。
- M3+：多后端抽象（LLVM/JIT）接入同一 `types.Program` 接口，开发后端提供
  REPL/预览，生产后端仍为 AOT；JIT 钩子在生产构建中编译期移除（§12.1）。

## 9. 诊断与可观测

- 诊断码分段见 [`../AGENTS.md`](../AGENTS.md) §4，渲染格式 `path:line:col: severity[code]: msg`
  + 源码行 + `^` 标注 + note（次要位置）。M2 增加 `--json` 与错误码文档（P2-6）。
- 编译器自身不做日志格式化分配；热点路径不分配（诊断只在错误路径）。

## 10. 测试与门禁（§19）

| 层 | 入口 | 说明 |
|---|---|---|
| 单元 | `zig build test` | 每个编译器模块一个 test binary |
| 端到端 | `./z test tests/cases` + `tests/run.sh` | stdout 与 `.expected` 逐字节比对 |
| 负向 | `tests/run.sh` | 断言退出码 1 + 预期诊断码出现 |
| 格式化 | `./z fmt --check` | 幂等性 |
| 基准 | `benchmarks/text_search/run.sh` | 同机、固定语料、可复现 |
| CI | `.github/workflows/ci.yml` | 上述门禁串联 |
