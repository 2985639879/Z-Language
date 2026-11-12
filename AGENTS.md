# AGENTS.md — Z 工具链仓库工作约定（团队执行版）

> 所有 Agent（含 Lead）在本仓库工作前必须读完本文件。规范原文见
> [`language-spec/Z-Language-Spec-v8.0.md`](language-spec/Z-Language-Spec-v8.0.md)。

## 0. 当前里程碑

**当前：M3-181**（M1 = 可运行最小工具链已交付；M2 = 语言/运行时/工具链/生态补齐）。
最终状态与未实现项以 [`docs/spec-compliance.md`](docs/spec-compliance.md)、
[`docs/compliance-report.md`](docs/compliance-report.md) 为准；验收门禁见
[`docs/m1-report.md`](docs/m1-report.md) §2，运行 `bash tools/docs_check.sh` 校验文档一致性。

M1 目标（已完成，历史）：

```text
.z 源码 -> lexer -> parser(AST) -> checker(类型/所有权/错误) -> C99 -> zig cc -> 自包含二进制
```

`z version/check/build/run/test/fmt/lint/new/ui` 全部可用，且通过：
单元测试（`zig build test`）+ 端到端用例（`tests/cases`）+ 负向用例（`tests/negative`）
+ 文本搜索基准（`benchmarks/text_search`）。

语言子集、当前不支持项、诊断码与内置函数见 [`docs/m1-language.md`](docs/m1-language.md) 与
[`docs/diagnostics.md`](docs/diagnostics.md)，**以这两个文件为准**。

> **M1.1 语法**：语句以 `;` 终止（RFC-0001 / ADR-0004）；block-like 语句（`if`/`while`/`for`/`match`/
> 裸块/`unsafe{}`/`try{}`/`defer{}`）不需要 `;`；换行是纯排版 trivia，无自动分号插入。
> 所有 `.z` 源码必须通过 `z fmt`（唯一权威）并且 `z fmt --check` 零改动。

## 1. 工具链（已锁定）

- Zig **0.14.1**：`/home/ZLanguage/.toolchain/zig-x86_64-linux-0.14.1/zig`
- 包一层 wrapper，避免全局缓存目录不可写：`/home/ZLanguage/.toolchain/bin/zig`
- 每次 shell 先执行（或直接用绝对路径）：

```bash
export PATH=/home/ZLanguage/.toolchain/bin:$PATH
```

- 构建 CLI + IDE：`zig build --prefix ./zig-out`（产物 `zig-out/bin/z` 与 `zig-out/bin/zide`）
- IDE 单测：`zig test --dep langsrv -Mroot=ide/src/test_root.zig -Mlangsrv=compiler/src/langsrv.zig`
- 跑全部单元测试：`zig build test`
- 只跑某模块测试：`zig test compiler/src/parser.zig`
- 端到端：`./z run examples/hello.z`、`./z check tests/negative/xxx.z`
- C 编译器：直接用 Zig 自带的 clang（`zig cc`），**不要**依赖系统 gcc 差异。

## 2. 仓库结构与归属（写权限边界）

| 路径 | 所有者 | 说明 |
|---|---|---|
| `language-spec/` | Lead | 规范原文，只读 |
| `compiler/src/token.zig` | **Lead（冻结）** | 词法 token 契约 |
| `compiler/src/ast.zig` | **Lead（冻结）** | AST 契约 |
| `compiler/src/diag.zig` | **Lead（冻结）** | 诊断/渲染契约 |
| `compiler/src/types.zig` | **Lead（冻结）** | 类型表示 + Program 契约 |
| `compiler/src/main.zig` | Lead | CLI 参数解析 |
| `compiler/src/lexer.zig` | frontend | 词法分析 |
| `compiler/src/parser.zig` | frontend | 语法分析 |
| `compiler/src/checker.zig` | semantics | 语义检查 |
| `compiler/src/codegen_c.zig` | backend | C99 代码生成 |
| `compiler/src/pipeline.zig` | backend | 编排水位：文件、import、zig cc、诊断渲染 |
| `compiler/src/fmt.zig` | tooling | `z fmt`（.z） |
| `compiler/src/zui.zig` | tooling | `.zui` 解析/格式化/编译期转换 |
| `compiler/src/langsrv/` | lang | 共享语言服务（高亮/诊断/补全/悬停/定义/引用/格式化），`zide` 与 `z lsp` 共用 |
| `ide/src/` | **Lead** | 官方 IDE 独立程序 `zide`（UI/编辑器/工程/任务/Win32+离屏后端），只经 `langsrv` 模块用编译器前端 |
| `runtime/` | backend | C 运行时（分配器、panic、字符串、SIMD 搜索、refcount） |
| `std/` | stdlib | Z 标准库源码 + `std/algorithms/` 算法注册表 |
| `examples/`, `tests/cases`, `tests/negative`, `tests/run.sh`, `benchmarks/` | stdlib | 示例、正/负向用例、基准 |
| `README.md`, `docs/`, `ROADMAP.md` | docs | 文档；不得夸大实现状态 |
| `adr/`, `rfcs/` | Lead | 架构决策/RFC |

**硬规则**：
1. 只写自己名下的文件。需要改冻结契约（token/ast/diag/types）时，发消息给 Lead 说明原因。
2. 不要 `git commit`/`git push`（Lead 统一提交）。不要删除别人的文件。
3. 不用 `cat` 读文件（用 read 工具）；不装新依赖；不访问网络（除 Lead 允许）。
4. 构建冲突：别的模块正在被改时 `zig build` 可能暂时失败。**只对自己的模块跑
   `zig test compiler/src/<你的文件>.zig`**；集成失败交给 Lead。
5. 报告中必须给出：改了哪些文件、跑了哪些命令、真实输出、未完成/已知缺陷。

## 3. 每步自检（提交给 Lead 前）

```bash
# 你的模块必须单独通过（这是你必须保证的）
zig test compiler/src/<module>.zig

# 端到端（backend/stdlib 负责；其他人尽力）
./z build examples/hello.z -o /tmp/hello && /tmp/hello
```

## 4. 诊断码约定（`diag.DiagBag.errf("E0301", span, ...)`）

| 段 | 领域 | 例 |
|---|---|---|
| E01xx | 词法/语法 | E0101 非法字符、E0104 期望 token |
| E02xx | 名字/类型 | E0201 未定义符号、E0202 类型不匹配、E0203 未知字段 |
| E03xx | 所有权/借用/可变性 | E0301 不可变赋值、E0302 移动后使用、E0303 借用冲突 |
| E04xx | 可空 | E0401 可空未处理、E0402 对非可空用 `if |v|` |
| E05xx | 泛型 | E0500 形态不支持、E0501 约束不满足、E0502 无法推断、E0509 单态化深度超限、E0510 单态化预算超限 |
| E06xx | 错误处理 | E0601 未处理的 `!T` 调用、E0602 块级 try 内 catch、E0603 catch 吞错、E0606 错误集不匹配、E0607 错误集命名错误、E0608 match 未穷尽错误集 |
| E07xx | 并发/不安全/动态分发 | E0701 unsafe 使用、E0702 非 Send 跨线程（占位）、E0704 重复 impl、E0705 dyn 构造失败、E0706 接口不可 dyn、E0710 spawn 不在 scope、E0711 不可失败函数失败 spawn、E0712 detach 可失败、E0713 非命名目标、E0714 scope 作值 |
| E08xx | .zui | E0801 属性顺序、E0802 未解析绑定、E0803 嵌套超限、E0804–E0807 语义/语法 |
| E09xx | 后端 | E0901 代码生成不支持/内部不一致（前端漏检时出现） |
| L0xxx | Lint 警告 | L0001 嵌套超 4 层、L0002 块级 try 超 5 行、L0003 未使用 |

完整码表（含 E0710–E0714、E0510、E0901 与 L0006 等）以 [`docs/diagnostics.md`](docs/diagnostics.md) 为准；
运行时 C 错误码段 -4001..-4015 见 [`docs/language-abi.md`](docs/language-abi.md) §3.1。

## 5. 沟通

- 需要契约变更 / 发现别人模块阻塞你 → `send_message` 给 `lead`（Lead 名 `lead`）。
- 不要等别人：先用 `error.NotImplemented` 占位，保证自己的文件可编译，再继续。
- 完成时给 Lead 发一条**结构化完成报告**（完成项 / 未完成项 / 测试命令与真实输出 / 风险）。
