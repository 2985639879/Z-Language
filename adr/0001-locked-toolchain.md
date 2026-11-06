# ADR-0001: 锁定 Zig 0.14.1 作为宿主实现语言

- 状态：已接受
- 日期：2026-11-06
- 决策者：Z 团队（Lead）

## 背景

规范 §1 规定宿主实现语言为 Zig 并锁定版本（§24 "Zig 版本变动影响工具链"）。
当前最新稳定版为 0.17.1，但 Zig 的 `std` 与 `build.zig` API 在 0.15–0.17 之间
发生破坏性变更（`std.Io` 重构、`ArrayList` 非托管化、`GeneralPurposeAllocator` 移除等），
而团队（含 AI Agent 协作者）对 0.14.x API 的掌握最可靠、社区文档最完整。

## 决策

锁定 **Zig 0.14.1**（`zig version` = 0.14.1），通过 `.toolchain/` 内置，仓库内所有
构建入口（`build.zig`、`./z`、teammate 命令）只认这个版本。升级必须走独立 PR，
附带全量单元/端到端/基准回归数据（§24），不得与功能 PR 混做。

## 后果

- 正面：API 稳定可预期；CI/teammate 命令可复现；不依赖系统 Zig。
- 负面：无法使用 0.15+ 新特性（如更新的 `std.Io`）；升级需一次性迁移成本。
- 缓解：运行时/标准库不直接依赖 Zig 的易变 API 面；编译器仅用 `std.mem`、
  `std.fs`、`std.process`、`std.fmt`、`std.AutoHashMap`/`ArrayList` 等稳定子集。
