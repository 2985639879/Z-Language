# 文档总索引（M3-288）

> 所有文档以**真实实现状态**为准；未实现/未达标项在对应文档显式标注，不夸大。

## 入门与总览

| 文档 | 内容 |
|---|---|
| [`../README.md`](../README.md) | 项目简介、快速开始、能力状态表、质量门禁 |
| [`../language-spec/Z-Language-Spec-v8.0.md`](../language-spec/Z-Language-Spec-v8.0.md) | 规范原文（v8.0，只读） |
| [`m1-language.md`](m1-language.md) | 语言子集、语法/类型/语句/表达式、标准库使用、当前不支持项、验收门禁 |
| [`architecture.md`](architecture.md) | 工具链架构、模块契约、错误/所有权模型、标准库与运行时布局、阶段状态 |
| [`compliance-report.md`](compliance-report.md) | 最终合规结论、逐节证据、明确不能声称项、后续优先级 |
| [`spec-compliance.md`](spec-compliance.md) | 规范章节 ↔ 实现矩阵（含附录 1–28 每里程碑验收） |

## 实现细节

| 文档 | 内容 |
|---|---|
| [`m1-report.md`](m1-report.md) | 交付报告：每轮验证命令与真实输出（M1→M2-27） |
| [`ide.md`](ide.md) | **`zide` 官方 IDE 用户手册**：构建/CLI/功能/快捷键/配置/无窗口验证/已知限制/源码地图 |
| [`ide-architecture.md`](ide-architecture.md) | IDE 架构与模块契约（分层、Canvas 抽象、各模块公开 API、Windows/离屏双后端） |
| [`ide-in-z.md`](ide-in-z.md) | **用 Z 重写 IDE 的现状与计划**：三条阻塞链（Windows 目标/运行时/语言服务）、阶段 M4-1..5 与验收、已落地前置件（`z check --json`、Win32 FFI 探针） |
| [`ide-windows-checklist.md`](ide-windows-checklist.md) | Windows 手工冒烟清单（W1–W14 + 已知限制 L1–L9 + 缺陷报告模板） |
| [`diagnostics.md`](diagnostics.md) | 诊断码目录（E01–E09、L0xxx）+ 约定 + 负向覆盖说明 |
| [`language-abi.md`](language-abi.md) | 值表示、vtable 布局（含泛型 interface 实例）、运行时 extern API/错误码段 |
| [`packages.md`](packages.md) | `z pkg`：清单/锁文件/离线命令/注册表协议/ed25519 签名/yank/cache |
| [`selfexpr-ctx.md`](selfexpr-ctx.md) | `--cc=self` 后端的 **ctx 布局与复位边界**：每函数复位清单、两趟结构、`sym_arr` 的取值域陷阱（改后端前必读） |
| [`selfexpr-error-payload.md`](selfexpr-error-payload.md) | 错误载荷 > 32 位的施工图：3 个用例各缺什么、为什么不能截断、寄存器对 vs 可写暂存区（ELF 现在只有一个 `PF_R\|PF_X` 的 `PT_LOAD`，写不了）、per-variant 布局表与 ctx 定宽区的整体后移清单（改后端前必读） |
| [`selfexpr-match-value.md`](selfexpr-match-value.md) | `match` 作值的施工图：为什么 `fe_primary` 编不了、如何把 380 行语句级 match 抽成 `fe_match_stmt(vslot)`、`TAILK`/`LASTK` 契约与四条边界探针（改后端前必读） |
| [`safety-checks.md`](safety-checks.md) | §8.4 安全检查消除模型、消融、测量方法学 v2/v3/v4 与数据（§1–§12） |
| [`../adr/`](../adr/) | ADR-0001 工具链锁定、0002 C99 后端、0003 M1 范围、0004 `;` 语句 |
| [`../rfcs/`](../rfcs/) | RFC 目录与索引（RFC-0001..0021，均含实现记录/状态） |
| [`../runtime/README.md`](../runtime/README.md) | C 运行时 API/错误码/自测命令（并发/通道/HTTP/net/WS/TCP/FastCGI/可观测） |
| [`../AGENTS.md`](../AGENTS.md) | 团队协作规则、写权限边界、诊断码分段、自检命令 |

## 基准与结果

| 文档 | 内容 |
|---|---|
| [`../benchmarks/text_search/results.md`](../benchmarks/text_search/results.md) | SIMD/naive/libc 文本搜索三方对比 |
| [`../benchmarks/code_size/results.md`](../benchmarks/code_size/results.md) | 代码体积门禁 A 行/B 二进制双指标与历史基线 |
| [`../benchmarks/safety/results.md`](../benchmarks/safety/results.md) | §8.4 安全检查开销 6 kernel（v2/v3/v4 与 M2-20 检查消除） |
| [`../benchmarks/http/results.md`](../benchmarks/http/results.md) | HTTP 吞吐、keep-alive、M2-27 C10K 诚实探针 |
| [`../ROADMAP.md`](../ROADMAP.md) | 已完成里程碑与 M3/M4 剩余计划 |
| [`../tools/fmt_check.sh`](../tools/fmt_check.sh)、[`../tools/docs_check.sh`](../tools/docs_check.sh) | 格式化门禁、文档一致性门禁 |
