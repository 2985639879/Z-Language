# Z 语言与工具链（M1）

> 设计规范：[`language-spec/Z-Language-Spec-v8.0.md`](language-spec/Z-Language-Spec-v8.0.md)（v8.0，团队执行版）
> 当前里程碑：**M1.1 — 可运行的最小 Z 工具链（语句以 `;` 结尾）**（设计见 [`docs/m1-language.md`](docs/m1-language.md)，语法变更见 [`rfcs/rfc-0001-semicolon-statements.md`](rfcs/rfc-0001-semicolon-statements.md)）

Z 是一门编译型、显式错误、显式所有权、安全默认的系统语言，宿主实现语言为 Zig（锁定 0.14.1）。
M1 打通完整链路：

```text
.z 源文件 ──► lexer ──► parser ──► 语义检查(类型/所有权/错误/可空) ──► C99 ──► zig cc ──► 自包含二进制
```

## 快速开始

```bash
./z version                 # 工具链信息
./z new demo && cd demo     # 脚手架
./z run src/main.z          # 编译并运行
./z check src/main.z        # 只做检查
./z test tests/cases        # 跑 #[test]
./z fmt --check examples    # 格式检查
```

构建编译器本身：

```bash
export PATH=/home/ZLanguage/.toolchain/bin:$PATH
zig build --prefix ./zig-out     # 产物 zig-out/bin/z
zig build test                   # 编译器单元测试
```

## M1 验收状态（实测，非声明）

| 能力 | 状态 | 证据 |
|---|---|---|
| 词法/语法 | ✅ | `zig test lexer/parser`：24 + 77 项 |
| 类型/所有权/错误/可空 检查 | ✅ | `zig test checker`：130 项；负向用例 14/14 |
| C99 后端 + 自包含二进制 | ✅ | `z build` 产出静态二进制；`--emit-c` 可审查 |
| 运行时（分配/panic/字符串/SIMD 搜索） | ✅ | `zig cc -Wall -Wextra -Werror` 零警告；三方差分一致 |
| `z check/build/run/test/fmt/lint/new/ui/version` | ✅ | 端到端用例 19/19 |
| 标准库 M1 子集（io/core/text/mem/sort） | ✅ | `tests/cases` 覆盖；算法注册表已建 |
| 格式化（.z/.zui） | ✅ | 42 个文件两遍幂等；`tools/fmt_check.sh` |
| 文本搜索基准 | ✅ | SIMD 对纯标量 4.6–11.5×，与 libc 同量级（见 `benchmarks/text_search/results.md`） |
| 并发、包管理、.zui 运行时、JIT/增量、LSP/DAP、泛型完整单态化 | ⛔ M2+ | 见 [`ROADMAP.md`](ROADMAP.md)，遇到即显式报错 |

编译器单元测试合计 **515** 项（token 1 / types 1 / lexer 24 / parser 77 / checker 130 /
codegen 6 / pipeline 138 / fmt 64 / zui 19）。M1 交付报告见 [`docs/m1-report.md`](docs/m1-report.md)；逐节实现状态见
[`docs/spec-compliance.md`](docs/spec-compliance.md)，诊断码见 [`docs/diagnostics.md`](docs/diagnostics.md)。

## 仓库结构

见 [`AGENTS.md`](AGENTS.md) §2 与规范 §21。团队协作规则、诊断码约定、构建命令也在 AGENTS.md。
