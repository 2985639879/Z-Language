# Z 语言路线图

详细规范-实现对照见 [`docs/spec-compliance.md`](docs/spec-compliance.md)。

## M1 / M1.1（已完成，2026-11-06）— 可运行工具链
- [x] 规范入库、仓库骨架、工具链锁定、ADR
- [x] lexer / parser / AST
- [x] 语义检查：类型、可变性、所有权/移动、借用、错误联合覆盖、可空
- [x] C99 后端 + 运行时（分配、panic、字符串、SIMD 搜索）
- [x] CLI：check/build/run/test/fmt/lint/new/ui
- [x] 标准库 M1 子集、正/负向用例（18/18 + 12/12）、文本搜索基准
- M1.1：语句分隔符改为必须的 `;`（RFC-0001 / ADR-0004），全仓库迁移完成
- 交付报告：[`docs/m1-report.md`](docs/m1-report.md)

## M2 — 类型系统与工程完备
- [x] 具体错误集 + 穷尽性检查（RFC-0002，M2-1，2026-11-06）
- [x] 泛型函数完整单态化 + 去重 + 深度上限（RFC-0004，M2-2）
- [x] 泛型聚合（struct/class/enum）+ 泛型方法单态化（RFC-0005，M2-3，2026-11-06）
- [x] turbofish/显式类型实参、显式 struct init、`@sizeOf(T)`、方法自身类型参数（RFC-0007，M2-6）
- [x] 单态化预算（E0510）+ 代码体积门禁（benchmarks/code_size，baseline，§5.4）
- [x] `comptime N` 值参数（RFC-0015，M2-19）：`Buf<T, comptime N: usize>`/`[N]T`/两实例/@sizeOf
- [x] 泛型 interface/impl + `dyn Container<T>`（RFC-0019，M2-25）
- [ ] interface 方法自身类型参数/关联类型、函数值/闭包（M3）
- turbofish/值参数 + 单态化代码体积门禁
- [x] 包管理最小闭环（RFC-0008，M2-8）：`z pkg` add/remove/update/list/verify/audit/sbom/publish-dry-run、确定性锁文件+树哈希、跨包 import
- [x] 注册表 HTTP/JSON 协议 + ed25519 签名/信任校验（RFC-0017，M2-23）
- [ ] TLS/https registry、yank/deprecate、重试/代理/私有认证、在线漏洞库（M3）
- `.zui` 编译期转换为 UI 构建代码 + headless 渲染
- Lint 规则全集（嵌套深度、块级 try 大小、错误收敛分层）

## M2-4 — 安全检查消除与开销测量（§8.4）
- [x] 消除 pass：BCE（for-in/while 归纳变量/常量索引/切片合并）、溢出值域证明、重复检查去重、常量折叠
- [x] `--stats` 统计 + `--ablate-checks` 消融（仅研究用）+ `benchmarks/safety` 6 kernel
- [ ] 达到 §8.4.2 目标（avg ≤5% / worst ≤8% / hotspot ≤3%）：需通用区间分析、LICM、CheckedSlice、冷热提示、跨块 CSE（M3）

## M2-5 — dyn 动态分发与接口一致性（§4.4，RFC-0006）
- [x] `dyn Interface` 胖指针/vtable/thunk/`?dyn`/按需产码；接口一致性 E0704–E0706
- [x] Drop 按规范保持显式（§4.2.5 禁止隐式析构）
- [x] fmt 可靠性修复：format→parse 门禁（2592 例矩阵回归）
- [ ] downcast / `Box<dyn T>` / 跨 ABI `extern "z-abi-v1"`（M3）

## M3 — 并发与后端
- 结构化并发、有界通道、select、取消点、背压
- HTTP 服务端（radix 路由、统一错误结构、分页/幂等/健康检查）
- OTel 对齐可观测性 SDK

## M4 — 生态与工具
- LSP/DAP、REPL、增量编译、热重载、profiler、覆盖率
- 包注册表、SBOM、签名、私有注册表
- edition/z fix 迁移工具、LTS

> P2 项（规范 §23）在补齐前保持「未提供/实验性」，见 `docs/spec-compliance.md`。
