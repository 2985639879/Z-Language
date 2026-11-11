# Z 语言路线图（截至 M2-27，2026-11-07）

详细规范-实现对照见 [`docs/spec-compliance.md`](docs/spec-compliance.md)；
最终合规结论见 [`docs/compliance-report.md`](docs/compliance-report.md)；
每轮验收与真实输出见 [`docs/m1-report.md`](docs/m1-report.md)。

## M1 / M1.1（已完成，2026-11-06）— 可运行工具链
- [x] 规范入库、仓库骨架、工具链锁定（Zig 0.14.1）、ADR-0001..0004
- [x] lexer / parser / AST / 冻结契约（token/ast/diag/types）
- [x] 语义检查：类型、可变性、所有权/移动、借用、错误联合覆盖、可空
- [x] C99 后端 + 运行时（分配、panic、字符串、SIMD 搜索）+ 自包含静态二进制
- [x] CLI：`check/build/run/test/fmt/lint/new/ui/version`
- [x] 标准库 M1 子集、正/负向 e2e、文本搜索基准
- [x] M1.1：语句分隔符改为必须的 `;`（RFC-0001 / ADR-0004）

## M2 语言与类型系统
- [x] 具体错误集 + 穷尽性（RFC-0002，M2-1）
- [x] 泛型函数完整单态化 + 去重 + 深度上限（RFC-0004，M2-2）
- [x] 泛型聚合（struct/class/enum）+ 泛型方法（RFC-0005，M2-3）
- [x] `dyn` 动态分发 + 接口一致性（RFC-0006，M2-5）
- [x] turbofish/显式类型实参、显式 struct init、`@sizeOf(T)`、方法自身类型参数（RFC-0007，M2-6）
- [x] 单态化预算 E0510 + 代码体积门禁（§5.4，M2-7）
- [x] `comptime N: usize` 值参数 + `[N]T`（RFC-0015，M2-19）
- [x] 泛型 interface/impl + `dyn Container<T>` 实例 vtable（RFC-0019，M2-25）
- [ ] interface 方法自身类型参数/关联类型、comptime 块/反射/预算（M3）
- [ ] 闭包/函数值捕获、`*const T`、slice 写穿、错误 payload、Drop（M3）

## M2 运行时/协议/生态
- [x] 结构化并发 v1：`scope`/`spawn`/`detach`/取消/`std.sync`（RFC-0009，M2-9a）
- [x] 有界通道与背压：`Channel<T>`/`select2_recv`/关闭（RFC-0010，M2-9b）
- [x] HTTP/1.1 服务端：keep-alive/chunked/路由/中间件/有界池/优雅停止（RFC-0011，M2-10）
- [x] 可观测性：日志/指标 Prometheus/请求追踪（RFC-0012，M2-11）
- [x] 测试框架：`#[test]/#[should_panic]/#[ignore]/#[bench]`/过滤/属性测试/快照（RFC-0013/0020，M2-12/26）
- [x] 标准库：集合/JSON/时间/编码/随机/进程/文件/UTF-8（RFC-0014/0021，M2-13/27）
- [x] 包管理：离线最小闭环（RFC-0008，M2-8）
- [x] 注册表 HTTP/JSON + ed25519 签名/信任 + cache（RFC-0017，M2-23）
- [x] yank/deprecate 协议与命令（RFC-0020，M2-26）
- [x] 网络客户端（TCP/HTTP client）+ OTLP 指标（RFC-0016，M2-21）
- [x] WebSocket 服务端（RFC 6455 子集，RFC-0018，M2-24）
- [x] TCP 服务端 + FastCGI 响应端（RFC-0020，M2-26）
- [x] OTLP trace 导出 `/v1/traces`（RFC-0020，M2-26）
- [ ] TLS/https、HTTP/2、WebSocket 客户端、FastCGI multiplex、registry 私有认证/漏洞库（M3）

## M2-4 §8.4 安全检查消除与开销测量
- [x] 消除 pass：BCE（归纳变量/常量索引/切片合并）、溢出值域证明、重复去重、常量折叠、
      守卫感知 BCE+LICM-lite（M2-14）、常量界/trip-count/%/字段值域（M2-17）、范围下标+checked 加消除（M2-20）
- [x] `--stats` + `--ablate-checks`（仅研究）+ `benchmarks/safety` 6 kernel
- [x] 方法学 v2/v3/v4：手写 C 基线、锚点等价、taskset、21 轮×3 次（M2-15/18/22）
- [x] 检查消除完成：主函数 0 检查；**hotspot 达标 +0.63%**
- [ ] §8.4.2 avg ≤5% / worst ≤8%：k_sieve 生成 C 结构/布局差异（非检查开销）→ M3 生成 C 优化/指令级测量

## M2 工具链与文档
- [x] `z fmt`（唯一权威，140 文件门禁）、`z lint`、`z ui dump/emit-z`、`z pkg`、`--stats`、`--monomorph-budget`
- [x] 诊断目录 [`docs/diagnostics.md`](docs/diagnostics.md)（E01–E09/L0xxx，只新增不复用）
- [x] ABI/vtable 布局 [`docs/language-abi.md`](docs/language-abi.md)（含泛型 dyn 实例与运行时错误码段）
- [x] 架构/语言子集/包管理/安全测量文档；RFC-0001..0021 实现记录；ADR-0001..0004
- [x] CI：build/单测/e2e/专项 e2e/fmt/code_size/safety/text/pkg/runtime 自测/文档一致性

## M3 — 异步运行时与网络栈
- [ ] epoll/kqueue 事件循环 + 每连接状态机 + 背压；C10K/P99 门禁（M2-27 探针已量化现状）
- [ ] TLS、HTTP/2、WebSocket 客户端/分片/deflate、FastCGI multiplex、HTTP 流式
- [ ] registry TLS/私有认证/漏洞库、undeprecate/allow-yanked、完整 TOML

## M3-70 官方 IDE（独立程序 `zide`，Win32 原生）
- [x] **独立程序**：`zig build` 产出 `z` 与 `zide` 两个可执行文件；`z ide` 子命令已移除，IDE 只通过 `langsrv` 模块共享语言服务
- [x] 分层：`gfx`（Canvas/离屏 RGBA/PNG）· `font`（内嵌位图字体）· `theme`（dark/light）· `platform`（事件/服务契约）
- [x] 控件库 `widgets.zig`：菜单/标签条/文件树/列表/问题/输出/输入框/命令面板/模态/状态栏/toast/tooltip/分隔条
- [x] 编辑器内核 `buffer.zig` + `editor.zig`：多光标/选区/撤销重做/自动缩进/括号配对/查找/补全/悬停/折叠标记
- [x] 共享语言服务 `compiler/src/langsrv/lang.zig`（复用 lexer/parser/checker/fmt，与 `z check`、`z lsp` 同源）：高亮/诊断/补全/悬停/定义/引用/格式化
- [x] 工程与任务 `project.zig`/`tasks.zig`：目录树 + git 状态 + 全局搜索 + `z check/build/run/test/lint` 子进程与问题解析
- [x] 应用外壳 `app.zig`：布局/焦点/命令分派/overlay/欢迎页/状态栏；`commands.zig` 命令表与默认键位；`session.zig` 设置与会话
- [x] 后端：`win32.zig`（Win32+GDI 双缓冲、输入映射、剪贴板、文件对话框、拖放、30ms tick）· `offscreen.zig`（截图/脚本自测）
- [x] CLI：`zide [path] [--theme] [--size] [--screenshot] [--selftest] [--no-persist] [--version]`
- [x] 验证：`zig build`（产出 `z` + `zide`）✅ · `zig build test` exit 0 · `-Dtarget=x86_64-windows-gnu -Doptimize=ReleaseSafe` → `z.exe` + `zide.exe` ✅ · `zide --selftest` 8/8 · `tests/ide/smoke.sh` ✅
- [x] 视觉对齐：`ide/src/metrics.zig` 单一度量（4px 栅格、统一栏高/行高/基线）
- [x] Windows GDI 真字体（CJK/emoji 正常）+ `GetTextExtentPoint32W` 度量同源 + `WM_DPICHANGED` 重建字体
- [x] 内嵌终端（`Ctrl+``，管道 shell：非阻塞读、256 KB 回滚、输入行）
- [x] 代码折叠（gutter 点击 / `Ctrl+Shift+[` / Fold All / Unfold All，隐藏行跳过 + 行尾提示）
- [x] 面包屑、状态栏可点分段、右键上下文菜单、菜单勾选/禁用态、查找命中计数、标签溢出滚动
- [ ] M4：断点调试（DAP）、LSP 客户端接入、真 PTY（ConPTY/openpty）、二级子菜单、Linux/macOS 原生窗口

## M4-IDE — 用 Z 语言重写 `zide`（规划，前置件已落地）

计划与验收见 [`docs/ide-in-z.md`](docs/ide-in-z.md)。依赖顺序不可跳：

- [x] **前置件 1**：`z check --json`（结构化诊断，外部编辑器/IDE 的标准通道）+ 单测
- [x] **前置件 2**：`examples/win32_probe.z`（Win32/GDI `extern fn` 声明通过前端，证明语言侧可行）
- [ ] **M4-1 Windows 运行时**：`zrt.c` 拆平台层，`zrt_win32.c` 实现内存/文件/线程/时间/panic，网络并发在 Windows 下桩化
- [ ] **M4-2 Windows 目标**：`pipeline` 支持 `x86_64-windows-gnu`，`z build --target ...` 产出自包含 exe
- [ ] **M4-3 Z 版窗口层**：`std/gui` + `zrt_ui_win32.c`（CreateWindowExW + GDI + 消息泵）
- [ ] **M4-4 Z 版 IDE 外壳**：移植 `ide/src/` 的度量/布局/面板/编辑器到 Z，语言服务走 `z check --json` / `z lsp`
- [ ] **M4-5 切换**：`zide` 默认由 Z 源码构建，Zig 版转为 legacy 或移除

## M4 — 生态与开发工具
- [ ] LSP/DAP（IDE 的调试器部分）、REPL、增量编译、热重载、profiler、覆盖率/mock/并行测试/fuzz/diff_test
- [ ] `z fix/doc/self`、edition 迁移、多 edition 并存
- [ ] UI 运行时（Win32/macOS）、JIT/增量后端、WASM、Windows 注册表

> P2 项（规范 §23）在补齐前保持「未提供/实验性」，见 [`docs/spec-compliance.md`](docs/spec-compliance.md)。
