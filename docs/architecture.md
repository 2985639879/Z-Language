# Z 工具链架构（M3-177）

> 规范依据：§1（产品目标）、§6（错误处理）、§7（Zig 引用与按需引用）、
> §8.3（编译器自身算法）、§9（内存）、§12（双后端）、§21（仓库结构）。
> 语言子集与实现状态见 [`m1-language.md`](m1-language.md)、[`spec-compliance.md`](spec-compliance.md)；
> ABI/vtable 布局见 [`language-abi.md`](language-abi.md)；包管理见 [`packages.md`](packages.md)。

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
  （表达式类型、函数签名、聚合/枚举/接口布局、错误码表、泛型实例化列表、
  `interfaces` 实例表（泛型 interface 以 mangled 实例名注册）、`impls`、`dyn_interfaces`、
  `comptime` 值环境），codegen 只读 Program + AST，不重新推断类型。
- **实例化（RFC-0004/0005/0015/0019）**：泛型函数/聚合/方法/interface 在 checker 中按
  mangled 键（`Box$i32`、`Buf$i32$4`、`Container$i32`）去重实例化；深度 >64 → E0509；
  实例数超预算 → E0510；`dyn Container<T>` 每实例独立 vtable。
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
- M2-1 具体错误集（RFC-0002）：`Set!T` 编译期为每个错误集分配全局码（E0606 集合匹配、
  E0607 集内变体唯一/命名、E0608 `match` 穷尽）；运行时只传 `uint32_t`，无 payload（RFC-0003 未实现）。

## 4. 所有权与借用（§4，M1 近似）

- `Copy` 分类：基础类型、`str`/切片/裸指针/借用、全 Copy 聚合 → 按值复制；
  `class` 与含堆成员的聚合 → 移动语义。
- 移动后使用 E0302；借用期间移动/赋值 E0303；`&mut` 需 `var` 且排斥其他借用。
- M1 借用活跃区间按**语句级**近似（借用在下一条语句前结束），不做完整 NLL；
  M2 保持该近似（负向测试覆盖"同语句内冲突"与"跨语句冲突"两类）；完整 NLL/CFG 借用检查、
  `*const T`、slice 写穿、Send/Sync 为 M3。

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
- 检查消除（§8.4，`--ablate-checks` 仅研究用）：归纳变量 BCE、常量下标、切片合并、
  重复去重、字面量折叠、值域溢出证明、循环不变式、守卫感知 BCE + LICM-lite（M2-14）、
  常量界/trip-count/字段值域（M2-17）、范围下标 + checked 加消除（M2-20）；主函数区域
  array/matrix/string/struct/sieve 已 0 检查。方法学 v4（M2-22）：手写 C 基线、taskset、
  21 轮×3 次独立测量；hotspot 达标、avg/worst 未达标（归因生成 C 结构/布局，见
  [`safety-checks.md`](safety-checks.md) §11–§12）。

## 7. 与 Zig 的关系（§7）

- 宿主实现：编译器用 Zig 0.14.1（`adr/0001`），**A 级**源码级引用 Zig `std`
  的稳定子集，无 FFI 跳板。
- 运行时用 C 实现，经 `zig cc` 静态编译进同一二进制：等价 A 级静态集成，
  无运行时桥接开销。
- Zig 原生库类型不得泄漏到 Z 公共 API（§7.3）：`runtime/zrt.h` 是编译期内部契约，
  Z 标准库以 `.z` 封装后导出。

## 8. 后端演进（§12）

- M1：C99 后端（`adr/0002`），AOT、静态自包含。
- M2：C99 后端补齐泛型实例/泛型 interface/dyn 实例 vtable、comptime 值参数、完整标准库；
  `.zui` 编译期转换（`z ui emit-z`/`z ui dump`）。
- M3+：异步运行时（epoll 事件循环）与多后端抽象（LLVM/JIT）接入同一 `types.Program` 接口；
  JIT 钩子在生产构建中编译期移除（§12.1）；UI 运行时（Win32/macOS）与 LSP/DAP 为 M4。

## 9. 诊断与可观测

- 诊断码分段见 [`diagnostics.md`](diagnostics.md)（E01–E09、L0xxx；只新增不复用），
  渲染格式 `path:line:col: severity[code]: msg` + 源码行 + `^` 标注 + note（次要位置）。
- 编译器自身不做日志格式化分配；热点路径不分配（诊断只在错误路径）。
- Z 程序侧可观测性：`std.log`/`std.metrics`/`std.trace` + OTLP/HTTP JSON 导出（M2-21/26）；
  运行时提供 wall clock/PRNG/静态槽/错误名等冷路径 API。

## 10. 测试与门禁（§19）

| 层 | 入口 | 说明 |
|---|---|---|
| 单元 | `zig build test` | **1288 项**（11 个 test binary），exit 0 |
| 端到端 | `./z test tests/cases` + `tests/run.sh` | stdout 与 `.expected` 逐字节比对；**正向 51/51 + 负向 79/79** |
| 负向 | `tests/run.sh` | 断言退出码 1 + 预期诊断码出现；**51/51** |
| 语言/库专项 | `tests/{http,observability,testing,stdlib_extra,fastcgi,otlp,registry,ws,net}/run.sh` | 40×3 / 18×3 / 11 / 29 / 10 / 13 / 26 / 13 / 19 |
| 包管理 | `tests/pkg_run.sh`、`tests/registry/run.sh` | 离线 14/14；注册表 26/26（loopback，含签名/yank/篡改） |
| 格式化 | `tools/fmt_check.sh` | **140 文件** canonical + 两遍幂等 + format→parse |
| 运行时自测 | `runtime/test_zrt*.c`（host+musl） | 并发 274 / HTTP 91 / net 47 / ws 54 / tcp 43 / legacy 533，0 failures |
| 基准/门禁 | `benchmarks/{text_search,code_size,safety,http}/run.sh` | 文本搜索、代码体积（A/B 双指标）、安全检查开销 v4、HTTP 吞吐/C10K 探针 |
| CI | `.github/workflows/ci.yml` | 上述门禁串联（含 loopback e2e） |

## 11. 标准库与运行时布局（M2-27）

| 区域 | 模块 | 说明 |
|---|---|---|
| 核心 | `std.io/core/text/mem/sort/collections/json/time/encoding/rand/process/fs` | UTF-8（RFC 3629 严格校验/编解码/边界）、JSON 解析/渲染、集合、时间/编码/随机/进程/文件 |
| 并发 | `std.sync/concurrency/channel` | 原子/Mutex/Condvar、`scope`/`spawn`/`detach`、有界 `Channel<T>`/`select2_recv`/背压 |
| 网络 | `std.net/http_client/http/ws/fastcgi` | TCP 客户端、HTTP/1.1 客户端与服务端、WebSocket 服务端、FastCGI 响应端（runtime `zrt_tcp_*`） |
| 可观测 | `std.log/metrics/trace/otlp/obs_rt` | 结构化日志、Prometheus 指标、span 环形缓冲、OTLP/HTTP JSON（`/v1/metrics`、`/v1/traces`） |
| 测试 | `std.test` | 断言/属性测试/bench/快照（`test_snapshot` + `Z_UPDATE_SNAPSHOTS`） |
| 运行时 C | `runtime/zrt.c` | 分配器/panic/字符串 SIMD/结构化并发/通道/HTTP 服务端/净客户端/WS/FastCGI/TCP/可观测静态槽；错误码段 -4001..-4015，`-Wall -Wextra -Werror` |

## 12. 阶段状态（对照规范章节）

- **已交付（M2-27）**：§3.1 语句/格式、§4（值/移动/可空/dyn）、§5（单态化/comptime 值参数/
  泛型 interface/预算）、§6（错误联合/具体错误集/块级 try）、§8.4 消除机制、§10.1–§10.6 并发 v1/
  通道/HTTP/可观测、§13.1/§13.3 包管理（离线+注册表+签名+yank）、§14.1 标准库、§15.2 HTTP 族、
  §16 CLI、§19.1 测试框架、§20–§22 流程与仓库结构。
- **未交付（M3/M4，见 [`spec-compliance.md`](spec-compliance.md) §逐章矩阵）**：
  §8.4.2 数值目标（hotspot 达标）、§10.2 异步/C10K、§15.2 TLS/HTTP2/WS 客户端/FastCGI multiplex、
  §13.3 registry TLS/漏洞库、§19.1 覆盖率/mock/并行、§11 UI 运行时、§12 JIT、§15.1 Windows GUI、
  §17.2 LSP/DAP、Windows 注册表、WASM。
