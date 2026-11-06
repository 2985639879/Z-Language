# Z 语言与工具链（M1）

> 设计规范：[`language-spec/Z-Language-Spec-v8.0.md`](language-spec/Z-Language-Spec-v8.0.md)（v8.0，团队执行版）
> 当前里程碑：**M1 — 可运行的最小 Z 工具链**（设计见 [`docs/m1-language.md`](docs/m1-language.md)）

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

## 状态

| 能力 | 状态 |
|---|---|
| 词法/语法/类型/所有权/错误/可空（M1 子集） | 实现中 |
| C99 后端 + 自包含二进制 | 实现中 |
| `z check/build/run/test/fmt/lint/new` | 实现中 |
| `std.io` / `std.text` / `std.mem`（M1 子集） | 实现中 |
| 并发、包管理、.zui 运行时、JIT/增量、LSP/DAP、泛型完整单态化 | 未实现（见 ROADMAP） |

逐节实现状态见 [`docs/spec-compliance.md`](docs/spec-compliance.md)。

## 仓库结构

见 [`AGENTS.md`](AGENTS.md) §2 与规范 §21。团队协作规则、诊断码约定、构建命令也在 AGENTS.md。
