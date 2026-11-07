# 规范 ↔ 实现对照矩阵（M1）

> 规范：[`language-spec/Z-Language-Spec-v8.0.md`](../language-spec/Z-Language-Spec-v8.0.md)（v8.0，团队执行版）
> 里程碑：**M1 — 可运行的最小工具链**。本表按规范章节逐节给出**真实**实现状态，
> 遵循 §23 路线图规则：未实现的能力必须显式标注，禁止默认假装可用。

## 图例

| 标记 | 含义 |
|---|---|
| ✅ | M1 已实现并有测试/门禁覆盖 |
| 🟡 | 部分实现：子集可用，缺口在「缺口」列列明 |
| ⛔ | 未实现：M2+ 计划；M1 遇到时必须报错/拒绝，不得静默降级 |
| 🅿️ | P2 路线图项（规范 §23），明确未提供 |

## 逐章对照

| § | 主题 | 状态 | M1 落地位置 / 缺口 |
|---|---|---|---|
| §0 | 一句话总览 | 🟡 | 算法优先/显式错误/显式类型与所有权已落地；并发、UI 运行时、安全消除 pass 未落地 |
| §1.1 | 产品目标 1–14 | 🟡 | 1–10 部分落地（编译/错误/所有权/打包）；11–14 中 `.zui` 仅解析+emit-z，包管理/版本演进未落地 |
| §1.2 | 非目标 | ✅ | 构建不携带 JIT/热重载；无 trace GC；无隐式异常 |
| §2 | 算法优先 | 🟡 | `/std/algorithms` 注册表 + SIMD 文本搜索 + 排序算法已注册；算法审查清单未形成 CI 必填项（M2） |
| §2.2–2.4 | 必须算法化的路径 / 审查清单 / 禁止项 | 🟡 | 文本搜索、哈希/集合（M1 未提供 map）、排序已算法化；其余路径 M2 |
| §2.5 | 算法注册表 | ✅ | `std/algorithms/registry.md`（名称/复杂度/最坏情况/基准链接/负责人） |
| §3.1 | 语法舒适性 | 🟡 | 一致性/可预测性/显式性/格式化器唯一权威已落地；嵌套深度与命名由 `z lint` 部分覆盖（L0001），完整规则 M2 |
| §3.2 | 面向对象 | 🟡 | 组合/接口/默认不可变/默认私有/可空显式/无隐式装箱已落地；相等与哈希契约、OOP 契约测试 M2 |
| §3.3 | 模块与工程 | 🟡 | 单文件 800 行、公开 API 文档模板已在 std 注释中执行；循环依赖检查器 M2 |
| §4.1 | 值/引用语义 | 🟡 | 值类型按值、`class` 移动、`&T`/`&mut T`、`*T` 仅 unsafe 已落地；引用计数 `shared` M2 |
| §4.2 | 移动与拷贝 | ✅ | 默认移动 + 移动后使用 E0302；`Copy` 分类；显式拷贝用构造；**析构为显式 `defer x.drop();`（规范 §4.2.5 禁止隐式析构，符合）** |
| §4.3 | 生命周期 | 🟡 | 借用/不可逃逸/移动失效由 checker 检查（语句级近似）；跨线程 Send/Sync M2 |
| §4.4 | 接口分发 | ✅ | 默认静态分发；`dyn Interface`（M2-5）与**泛型 `dyn Container<T>` 实例 vtable（M2-25，RFC-0019）**：2 字胖指针、版本化 vtable（槽位=声明序）、thunk、`?dyn`、按需生成；no downcast/`Box<dyn>`（M3）；无隐式 vtable |
| §4.5 | 可空类型 | ✅ | `?T`、`if |v|`、`orelse`、`.?`；隐式解包 E0401/E0402 |
| §5.1–5.2 | 泛型单态化/语法 | ✅ | 泛型函数（M2-2）、泛型 struct/class/enum + 方法（M2-3）、显式类型实参/`@sizeOf(T)`/方法自身类型参数（M2-6）、`comptime N` 值参数与 `[N]T`（M2-19）、**泛型 interface/impl + `dyn Container<T>` 实例 vtable（M2-25，RFC-0019）**；多实例/去重/约束/E0509/E0510；未支持：interface 方法自身类型参数/关联类型（M3） |
| §5.3 | comptime | ⛔ | M1 不支持 `comptime` 块/反射（`@sizeOf` 内建除外），遇到报未实现 |
| §5.4 | 单态化预算/代码体积门禁 | ✅ | 等价实例化去重（C 层 1 份）；**预算 `monomorph_budget`（CLI/`z.pkg`/默认 256）超限 E0510（M2-7）**；**代码体积门禁 `benchmarks/code_size`（baseline；>5% REVIEW、>10% BLOCK）**；ReleaseFast 体积对比未做（M3） |
| §6.1–6.4 | 错误处理 | 🟡 | `!T`/`!void`、逐行 try、catch、match；E0601/E0602/E0603；**具体错误集 `Set!T` + E0606/E0607/E0608（M2-1，RFC-0002）**；错误 payload 未实现（RFC-0003） |
| §6.5 | 块级 try | ✅ | 纯脱糖；块内就地 catch E0602；与逐行 try 产物等价性用例在 `tests/` |
| §6.6 | 错误收敛分层 | 🟡 | 边界层模式在 examples/std 中示范；自动化检查（L0004 `!T` 泛滥）M2 |
| §7.1–7.2 | 两级引用/FFI 禁令 | 🟡 | 运行时 C 静态链接（等价 A 级）；B 级 FFI 审计门禁 M2（M1 无 B 级调用） |
| §7.3 | Zig 库二等公民 | ✅ | Z 公共 API 无 Zig 类型泄漏（`runtime/zrt.h` 为编译期内部契约） |
| §7.4 | 按需引用 | 🟡 | `pipeline` 只生成可达函数/类型（惰性代码生成）；平台专属 `z check` 矩阵与二进制体积基准 M2 |
| §8.1–8.2 | 性能规范/文本搜索 | 🟡 | 无基准不优化规则已执行；SIMD 2–4 字节路径 + naive 参考 + 差分/基准；验收目标 5×/10–20× 待基准实测填表 |
| §8.3 | 编译器自身算法 | 🟡 | lexer 线性扫描（SIMD 快路径 M2）、parser 错误恢复、安全检查保留；SSA/寄存器分配/增量编译 M2+ |
| §8.4 | 安全检查消除 | 🟡 | for-in/while 归纳 BCE、常量索引、切片合并、重复去重、字面量折叠、值域溢出证明、循环不变式、cold panic、**M2-14 守卫感知 BCE + LICM-lite（`if/while` 条件事实、偏移、`@len` 提升）**；消融 `--ablate-checks` 仅研究；**M2-20 检查消除完成 + M2-22 方法学 v4 最终判定**：avg **+8.24%–+8.86%**（≤5% ✗）、worst k_sieve **+37.17%–+40.67%**（≤8% ✗）、hotspot k_string_scan **−0.77%–+0.65%**（≤3% ✓ 3 次全部达标）；`--stats` 124/121，array/matrix/string/struct/sieve 主函数区域 0 检查/0 checked 算术；k_sieve 剩余差异经三方对照归因为**生成 C 结构/布局差异而非检查开销**（safe 813.6ns 快于 ablated 1235.1ns）；5/6 kernel ±7% 内。历史：M2-17 +5.85%（锚点不等价口径）、M2-18 v3 +8.28%/hotspot +0.63%：M2-15 avg +22.24% → M2-16 +10.88% → **M2-17 avg +5.85%**（≤5% ✗）、worst +20.33%（≤8% ✗）、hotspot k_string_scan +8.03%（≤3% ✗）；struct 已达标（−1.26%）；matrix/string 剩余 gap 经 safe↔ablated 对照（+2.5pp/+0.6pp）归因为 clang 对生成 C 的循环形态差异而非检查开销（见 safety-checks §9）；剩余优化 M3 |
| §9 | 内存优化 | 🟡 | 显式分配器、Arena（Z 实现）、无隐藏全局分配器；分配速率门禁 M2 |
| §10 | 并发与后端 | 🟡 | M2-9a 结构化并发（`scope`/`spawn`/`detach`/取消/E0710–E0714/std.sync）、M2-9b 有界通道 `Channel<T>`/`select2`/关闭/背压/取消、M2-10 HTTP 服务端（有界池+背压+超时+优雅停止）、M2-11 可观测性（结构化日志/指标 Prometheus/请求追踪，RFC-0012）；`select` 语法/异步 I/O/线程池/C10K 门禁/OTLP = M3 |
| §11.1 | `.zui` | 🟡 | 解析/`z fmt` 大括号块式/属性顺序/`z ui dump`/`emit-z` 编译期转换；UI 运行时与 Win32 后端 M2 |
| §11.1.8 | 主题令牌 | 🟡 | `theme/default.ztheme` 语义令牌 + light/dark；`.zui` 内联裸值检查 M2 |
| §11.2 | 后端 serve HTML/Vue | 🟡 | **M2-10：`std.http` 提供 HTTP/1.1 静态/动态响应（`Response.text/bytes`，Router 路由/中间件）**；HTML 模板渲染（§11.1）、Vue/SFC（`.zui`）、XSS 自动转义辅助 = M3 |
| §12 | JIT/增量/热重载 | ⛔ | M4；生产构建不含相关钩子（当前即无） |
| §13.1–13.2 | 库生态/Zig 引用 | ✅ | `z.pkg` 清单（package/dependencies/zig-dependencies A/B+reason/compiler）；**`z pkg add/remove/update/list/verify/audit/sbom/publish --dry-run`（M2-8，RFC-0008）；跨包 `import <pkg>.<module>` 编译；锁文件+树哈希+SBOM**；zig-deps 仅记账不下载（M3） |
| §13.3 | 包管理版本/发布 | 🟡 | SemVer/约束、锁文件、verify、SBOM、离线 publish、M2-23 注册表 HTTP/JSON + ed25519 签名/信任 + cache、**M2-26 yank/deprecate 协议与命令（add/update 跳过 yanked、deprecated 警告，registry e2e 26/26）**；TLS/https、重试/代理/私有认证、在线漏洞库、undeprecate/allow-yanked = M3 |
| §13.4 | edition 演进 | 🟡 | `edition = "z2026"` 已在清单/`z version` 体现；多 edition 并存与 `z fix` M2 |
| §14.1 | 标准库范围 | 🟡 | `std.io/core/text/mem/sort` M1 子集；其余模块未实现（表中"必须"项在 M2 补齐） |
| §14.2–14.3 | API 设计/清单 | 🟡 | 文档模板（复杂度/分配/错误/线程安全）已在 std 执行；"无 Zig 类型泄漏"由结构保证；自动检查 M2 |
| §15.1 | Windows GUI | ⛔ | M2（`.zui` 已可编译期转换，渲染后端未实现） |
| §15.2 | HTTP 语义 | ✅ | M2-10 服务端、M2-21 HTTP 客户端、M2-24 WebSocket 服务端、**M2-26 通用 TCP 服务端 + FastCGI 响应端（FCGI 1.0 记录：BEGIN/PARAMS/STDIN→STDOUT/END，e2e 10/10）**；WebSocket 客户端/分片/deflate/TLS/HTTP2/FastCGI multiplex = M3；吞吐门禁待异步运行时 |
| §15.3 | 数据层 | ⛔ | M3（官方库，非标准库） |
| §16 | CLI 规范 | 🟡 | `z` CLI 已有 `--help/--version`/退出码 0/1/2 约定；**被 `z new` 生成的项目模板**尚未验证 `--help` 本地化等 M2 项 |
| §17.1 | 工具清单 | 🟡 | `fmt/lint/check/build/run/test/new/ui/version` 可用；pkg/fix/lsp/dap/profile/coverage/repl/self M2–M4 |
| §17.2 | 调试信息/LSP/DAP | ⛔ | M4 |
| §18 | 安全编码指南 | 🟡 | 无 SQL/HTTP 面故注入项不适用；密钥硬编码 Lint、Secrets 脱敏、TLS M2–M3 |
| §19.1 | 测试框架 | ✅ | M2-12（RFC-0013）属性/bench/filter/断言/属性测试；**M2-26 快照测试 `test_snapshot`（tests/snapshots + Z_UPDATE_SNAPSHOTS，e2e testing 11/11）**；mock/覆盖率/并行/`#[fuzz]`/`#[diff_test]` = M3 |
| §19.2 | CI 门禁 | 🟡 | 门禁 1–6、25 已接入 `.github/workflows/ci.yml`；9–24 中依赖未实现能力的条目 M2–M3 |
| §20 | 评审流程 | ✅ | ADR-0001..0003、RFC 模板、PR 检查清单在 `docs/`/`adr/`/`rfcs/` |
| §21 | 仓库结构 | ✅ | 与规范 §21 对齐（compiler/runtime/std/gui/theme/tests/benchmarks/examples/docs/adr/rfcs） |
| §22 | PR 检查清单 | 🟡 | M1 适用条目已可执行；类型/泛型/并发/UI/HTTP/包管理相关条目随能力落地 |
| §23 | P2 路线图 | 🅿️ | 全部未提供；`ROADMAP.md` 与本文档标注，禁止默认可用 |
| §24 | 风险与应对 | 🟡 | 已识别并写入 ADR/AGENTS；审计型应对（体积/开销/漏洞扫描）随能力落地 |

## M1 明确的"不能声称"

以下规范要求**尚未**被本项目满足，任何文档/汇报不得声称已满足：

1. §8.4.2 综合开销 ≤5% / 消融 ≤8% / 热点 ≤3% —— 消除 pass 已实现并实测，但**未达标**
   （avg +22.87% / 最差 +33.71% / 热点 +33.71%，见 `docs/safety-checks.md`）。
2. §8.2 文本搜索"不低于 Zig std 5 倍" —— M1 只提供 SIMD/naive/libc 三方基准，
   对比对象是 libc `strstr` 与本站 naive，**不是** Zig `std.mem.indexOf`。
3. §10 高并发门禁（C10K）、OTLP/OTel 导出、§17 LSP/DAP —— 未实现/部分。
4. §19.2 第 9–24 条门禁 —— 依赖的能力未实现，只接入可执行的 1–6 与 25。
5. §13.3 供应链安全（签名/SBOM/漏洞扫描）—— 未实现。
6. v1 不承诺稳定 ABI（§13.4.6），M1 的 C ABI 为内部实现细节。

## M1 之后的优先级（与 ROADMAP 一致）

M2：具体错误集、dyn、Drop、泛型完整单态化、`.zui` UI 运行时、包管理最小闭环、
完整 Lint、安全消除 pass + 开销基准、算法审查 CI 门禁。

---

## 附：M1 验收实测（2026-11-06，本机 4 vCPU / Debian 13 / Zig 0.14.1）

| 验收项 | 命令 | 实测结果 |
|---|---|---|
| 编译器构建 | `zig build` | 成功，`zig-out/bin/z` |
| 编译器单测 | `zig build test` | 1174 项通过（11 个模块，exit 0） |
| 运行时 C 编译 | `zig cc -std=c11 -O2 -Wall -Wextra -Werror -c runtime/zrt.c` | 零警告零错误 |
| 正向端到端 | `sh tests/run.sh` | positive **27/27**，negative **42/42**，RESULT: PASS |
| 格式化门禁 | `tools/fmt_check.sh` | 63 个文件 canonical + 两遍逐字节幂等 |
| `.zui` 编译期转换 | `z ui dump` / `z ui emit-z examples/todo.zui` | 树形 dump 36 行、emit-z 67 行 Z builder，无运行时解析器 |
| 文本搜索基准 | `bash benchmarks/text_search/run.sh` | 2–64B 模式：SIMD vs 纯标量 **4.6–11.5×**；vs libc `strstr` 0.7–1.5×；三方 hits/checksum 一致 |
| 脚手架 | `z new demo && z run demo/src/main.z` | 输出 `hello from Z` |
| 标准库 API 可调用性 | `tests/cases/stdlib_api.z` | `std.sort`（数组→切片）、`mem.Arena` 跨模块方法、`std.text` 搜索、`std.core` 全部经端到端验证 |
| 诊断 | `z check` 负向集 | 13 类诊断码（E0104、E0201/2/3、E0301/2/3、E0401/2、E0601/2/3）均按预期触发 |

**仍然不声称**（与上文一致）：安全消除 pass 与 ≤5% 开销目标（M2）、相对 Zig 标准库
≥5× 文本搜索目标（需 Zig FFI 桥，M1 未提供）、并发/HTTP/LSP/DAP/包管理（M2+）。

## 附 2：M1.1（2026-11-06）— 语句分隔符改为 `;`

- 规范所有者要求语句必须有 `;` 分隔符；按 §20.1 走 RFC：[`rfcs/rfc-0001`](../rfcs/rfc-0001-semicolon-statements.md) + [`adr/0004`](../adr/0004-semicolon-statements.md)。
- 影响：parser 严格化（缺 `;` → E0104）；换行成为纯 trivia；`z fmt` 保留/规范化 `;`；
  全仓库 40 个 `.z` + 编译器内嵌片段迁移；新增负向用例 `E0104_missing_semicolon[_import]`。
- 验收：`tests/run.sh` 正向 **20/20**、负向 **19/19**；`zig build test` **600** 项；fmt 52 文件幂等。
- 这属于 §3.1.1「同一语义只有一种写法」的落实：语句边界由 `;` 唯一决定，不做 ASI。

## 附 3：M2-1（2026-11-06）— 具体错误集（RFC-0002）

- 语法：`error Name { variant, ... }`、`Set!T`（`error` 为上下文关键字，未改 token 契约）。
- 语义：错误集收集/命名（E0607）、`Set!T` 成员与传播检查（E0606）、`match err` 穷尽性（E0608）；
  旧 `!T` 推断语义不变；C ABI 不变（`uint32_t` 错误码，0=ok）。
- 后端：`Z_ERR_<name>` 常量、穷尽 match 比较链 + `zrt_panic` 静态保护（零分配）。
- 标准库示范：`std/mem.arena_init -> AllocError!Arena`。
- 验收：正向 **20/20**、负向 **19/19**（新增 E0606×2/E0607/E0608×2）、`zig build test` **600** 项、
  fmt 52 文件幂等；`errorsets.z` 端到端输出正确。
- M2-1 取舍：变体名全局唯一 ⇒ 非空集合间无真子集传播；推断 `!T` 暂视为 any（M2.2 收紧）。

## 附 4：M2-2（2026-11-06）— 泛型完整单态化（RFC-0004）

- `compiler/src/instantiate.zig`：类型替换 + 全 AST 深拷贝（8 专项测试）。
- checker：去重（`findInstantiation`）、克隆体独立检查、调用点 `call_mangled`、
  递归防环、深度上限 64 → `E0509`；删除 M1"每泛型函数单实例"限制。
- codegen：按 `Program.instantiations` 生成实例（`z_g_<mangled>` 前缀，用户命名空间隔离 +
  撞名确定性后缀，修复 `max<T>` vs `max_i32` 的 C 重定义）。
- 验收：正向 **21/21**、负向 **23/23**（E0500/E0501/E0502/E0509）、`zig build test` **752** 项、
  fmt 57 文件幂等；`generics.z` 生成 C 中 10 个实例符号各 1 份定义（去重成立）。
- 范围外（M2-3）：泛型聚合/泛型方法/泛型函数作值/turbofish/`comptime N` 值参数。

## 附 5：M2-3（2026-11-06）— 泛型聚合与泛型方法（RFC-0005）

- parser（契约 v1.6）：`enum Name<T>` 声明可解析（`ast.EnumDecl.generics` 新增）。
- `instantiate.zig`：`Env.structDecl` / `Env.enumDecl` 深拷贝 + 类型替换。
- checker：类型位置实例化（struct/class/enum）、实例方法三趟克隆注册、struct init 期望类型解析、
  泛型 enum 字面量/match、E0500 收窄（未实例化/方法自身类型参数等）。
- codegen：实例 typedef `z_g_<mangled>`、实例方法、struct init/字段/方法、泛型 enum 标签；
  泛型 base 声明不产码，去重每实例 1 份。
- std：新增 `std/collections.z`（`Box<T>`/`Pair<A,B>`）。
- 验收：正向 **23/23**（新增 generic_aggregates/generic_enums e2e）、负向 **27/27**
  （E0500/E0501/E0502 泛型聚合变体）、`zig build test` 当轮 809 项、fmt 63 文件幂等。
- 已知限制：turbofish / 显式类型实参 struct init（`Box<i32>{...}`）/ 方法自身类型参数 /
  comptime 值参数仍 E0500（M2-4）；泛型 interface 声明仍不支持。

## 附 6：§8.4 安全检查消除（2026-11-06）

- 消除 pass（§8.4.3 的 1/2/3/6/8 条）：for-in/while 归纳变量 BCE、`[N]T` 常量索引编译期消除、
  切片常量范围合并、重复检查去重、字面量折叠、值域溢出证明、循环不变式字段范围不动点、
  cold panic；范围在 mutation/未知循环/`&mut` 后失效（安全优先）。
- 工具：`z build --stats`（emitted/eliminated 分类 + C 行数）；`z build --ablate-checks`
  （**仅研究用**消融基线，默认永不关闭检查）。
- 基准：`benchmarks/safety/` 6 kernel（数组/嵌套/字符串/排序/结构体/筛法），
  emitted 147 / eliminated 97（66%），三模式 checksum 一致，`emitted` 与生成 C 交叉校验。
- **实测未达标**：avg +22.87%（≤5% ✗）、worst +33.71%（≤8% ✗）、热点 +33.71%（≤3% ✗）；
  剩余优化：通用区间分析、LICM、CheckedSlice、冷热提示、跨块 CSE（M3）。
- 未覆盖 kernel：哈希表 / 序列化 / 并发队列（对应 std 能力未实现，明确不声称）。

## 附 7：M2-5（2026-11-06）— `dyn` 动态分发与接口一致性（RFC-0006）

- 契约 v1.7：`ImplInfo/ImplMethod`、`InterfaceInfo.method_names`（声明顺序 = vtable 槽序）、
  `Program.impls/dyn_interfaces/implements/findImpl`。
- checker：`dyn I` 类型、`&T/&mut T → dyn I` coercion（具体值/未 impl → E0705）、dyn 方法调用、
  接口一致性（缺失 E0202、重复 impl E0704、`Self` 非接收者/泛型方法 E0706）；删除 E0604。
- codegen：`z_dyn_I` 胖指针、`z_vt_I`（版本化）+ `z_vt_I_T` + thunk、间接调用、`?dyn`、按需产码；
  `Z_VT_VERSION=1`（[`language-abi.md`](language-abi.md)）。
- Drop：规范 §4.2.5 禁止隐式析构，M2 仅显式 `defer x.drop();`；e2e 验证正常/错误传播路径均执行。
- **fmt 可靠性修复**（M2-5 期间发现）：struct init 换行分隔符在格式化时丢失（修复前 2592 例矩阵
  1232 broken），修后 format→parse 0 broken；`tools/fmt_check.sh` 新增 "format→parse" 门禁
  （70 文件 canonical + idempotent + parseable）。
- 验收：正向 **24/24**、负向 **31/31**、`zig build test` 全绿、fmt 门禁升级、dyn e2e 静态/动态一致。
- 限制：无 downcast/`Box<dyn>`（M3）；`@sizeOf(dyn Shape)` 源码写法暂不支持；dyn 借用无 NLL。

## 附 8：M2-6（2026-11-06）— 显式类型实参 + 泛型方法（RFC-0007）

- AST v1.8：`Expr.call.type_args`、`Expr.struct_init.type_args`、`Expr.builtin.type_arg`。
- parser：turbofish（词法相邻 + 平衡扫描消歧，`f<i32>(x)` vs `a < b`）、`Box<i32>{...}`、`@sizeOf(Type)`（type-first + 表达式回退）。
- checker：显式实参优先/约束/个数（E0500/E0501），显式 init 与期望类型冲突 E0202，`@sizeOf` 类型解析，
  方法自身类型参数实例化（`Box$i32.with$str`、去重、E0509、方法体内再实例化）。
- codegen：`@sizeOf(T)` → `sizeof`（i32=4、dyn=16、[16]i32=64）、显式 init C 字面量、
  泛型方法实例 + receiver 调用、turbofish 与推断共用同一 C 函数；dyn vtable 进一步按需。
- fmt：turbofish/显式 init/`@sizeOf` 排版 + 消歧（与 parser 规则一致）+ ≈711 例属性矩阵。
- 验收：当轮正向 **25/25**、负向 **37/37**（新增 6 组 E0500/E0501/E0502/E0202）、`zig build test` 996 项、
  fmt 78 文件 canonical + parseable；去重证据：`z_g_find_max_i32` 单一定义。
- 限制：部分显式+部分推断不支持（E0500）；泛型方法不能作值/不能 dyn 调用；`@sizeOf` 裸标识符按类型优先。

## 附 9：M2-7（2026-11-06）— 单态化预算与代码体积门禁（§5.4）

- `z build --stats` 新增 `monomorph: funcs/aggregates/methods/total` 与 `C bytes`；
  `--monomorph-budget N`、`z.pkg [compiler] monomorph_budget`、默认 256；超限 → E0510。
- `benchmarks/code_size/`：6 个固定程序 + committed baseline（-O ReleaseSafe、静态 musl），
  门禁 Δ≤5% OK、>5% REVIEW(exit 1)、>10% BLOCK(exit 1)；`--update-baseline` 需人工评审；
  首次基线（二进制字节/C 行/实例数）已入库，回归 +0.00% PASS。
- 实例统计示例：`generics_explicit.z` → `funcs=3 aggregates=4 methods=2 total=9`；
  `--monomorph-budget 2` 触发 E0510（真实输出）。
- 限制：baseline 绑定工具链/平台/构建模式；C lines/实例数仅归因；未做 ReleaseFast 体积对比。

## 附 10：M2-8（2026-11-06）— 包管理最小闭环（RFC-0008）

- `compiler/src/pkg.zig`（2.4k 行）：TOML 子集清单、SemVer（精确/^/~）、SHA-256 树哈希、
  确定性 `z.lock`（传递依赖/环检测/深度 64/逐边约束）、`add/remove/update/list/verify/audit/
  sbom/publish --dry-run`；`yank/deprecate` → offline exit 2；audit 明确"无漏洞库"。
- pipeline：项目根发现（向上找 z.pkg）、`pkg.dependencyRoots`、跨包 import
  （`pkg.module`/`pkg.a.b`/`pkg` 根）、多包合并/环检测/按需加载、缺锁/哈希失配明确失败。
- e2e：`tests/pkg_run.sh` 14/14（add→list→verify→audit→sbom→publish-dry-run→跨包 build/run；
  篡改依赖→verify 失败→update 恢复；yank offline；约束不满足；清单语法错误）。
- 诚实边界：注册表/网络/签名/在线漏洞库/zig-deps 下载 = M3；`z pkg verify` 仓库自身 trivially 通过。

## 附 11：M2-9a（2026-11-06）— 结构化并发 v1（RFC-0009）

- 运行时（C11+pthread）：TLS scope 栈、enter/leave/cancel、spawn/detach（args 堆拷贝 + thunk 错误码）、
  `zrt_check_cancelled`、SeqCst 原子 i32/i64/bool、Mutex/Condvar、线程上限 256（超限返回错误码）；
  C 自测 **123 checks / 0 failures**（1000 spawn/join、64 并发累加、嵌套 scope、取消传播、detach、
  leave 幂等、上限）。
- 语言：`scope {}`（E0714 作值拒绝）、`spawn f(args);`（仅 scope 内 E0710；失败目标在不可失败
  函数内 E0711）、`detach f(args);`（E0712）、命名目标 E0713；取消点
  `std.concurrency.check_cancelled()`；spawn 参数移动；泛型 spawn `call_mangled`。
- codegen：scope 统一 unwind（提前退出 cancel→defers→join）、spawn/detach args+thunk、`-pthread`
  静态链接；e2e `concurrency.z` 输出 `counter=200 nested=400 caught=boom cancelled=true
  detached=true thread_ok=true`（连续 3 次 sha256 一致）。
- std：`std/concurrency.z`、`std/sync.z`（`#![unsafe]`；AtomicI32/64、Mutex、Condvar）；
  新增 ref→raw cast `&expr as *mut T`（**仅 unsafe**，E0701 门禁）支撑原子字段指针。
- code_size 门禁升级为**双指标**（A=C lines 主指标 / B=二进制 / C=monomorph 信息性）；
  M2-9a 运行时固定体积 +13.9%（C lines/monomorph 不变）已评审重基线（reason/reviewed_by 入库）。
- 验收：当轮正向 **26/26**、负向 **42/42**（新增 E0710–E0714 5 组）、`zig build test` 当轮 1122 项、fmt 当轮 95 文件
  canonical+parseable、文本/安全/代码体积基准通过。
- 诚实限制：每 spawn 一 OS 线程（非 §10.2 目标模型，M3 替换）、无 Send/Sync 静态检查、
  无 Channel/select/背压/async fn（M2-9b/M3）、`let` 原子变量写不回写、无一元 `!`。

## 附 12：M2-9b（2026-11-06）— 有界通道与背压（RFC-0010）

- runtime：环形缓冲 + condvar 通道（send/recv/try_*/close/len/capacity/select2）、MONOTONIC
  时钟；关闭排空语义、close 幂等、select2 显式优先级（a 优先）且数据优先于关闭；阻塞等待
  10ms 片轮询取消；C 自测 **220 checks / 0 failures**（取消延迟 0.17–0.28ms）。
- std/channel.z：泛型 `Channel<T>` + `channel_new<T>` + `select2_recv<T>` + `ChannelError`；
  @alloc/@sizeOf + unsafe 指针在 Z↔runtime 间传递元素（通道不做元素 Drop，文档标注）。
- checker：deref lvalue 写穿、pointer→raw cast 统一 E0701 门禁、跨模块泛型聚合方法体延迟检查
  （修真实 bug）、`let _`、let 初始化器嵌套借用语句级、`&Channel<T>` 泛型推断。
- e2e `channels.z`：背压/try 满空/close 语义/select2 优先级/取消/E0607 共存；16 行确定性输出，
  3 次 sha256 一致（`09b63cce…`）。
- E0607 裁决：保持错误变体名全局唯一（不改 C ABI）；std.concurrency 用推断错误集复用 `.cancelled`。
- 限制：无 select 语法/动态通道集合/无界通道（M3）、无元素 Drop、free 单所有者、取消 ≤10ms。

## 附 13：M2-10（2026-11-06）— HTTP/1.1 服务端（RFC-0011）

- 语言：函数指针间接调用/函数作值（backend）、fn↔`*mut u8` unsafe cast（E0701 门禁）、
  `let _` 丢弃、void 绑定 E0202；使 handler/中间件/桥接可用。
- E0607 放宽为**错误集内唯一**（跨集同名变体共享全局错误码，无 ABI 变化），
  `std.http` 与 `std.channel` 可同程序 import；模块顶层符号加前缀（M2 合并命名空间现状）。
- runtime（zrt.c/h，+1.4k）：有界工作池 HTTP/1.1（accept + 1..64 worker + 有界队列 503）、
  解析限制（行 8K/头 32K/头数 100/body 1MiB → 400/431/413）、chunked 请求与响应、
  keep-alive（1.1 默认/1.0 显式/每连接 100 请求）、HEAD、自动 Date/Server、5s 读超时、
  SIGINT/SIGTERM + scope 取消优雅停止、TCP_NODELAY + 单次 sendmsg；
  C 自测 **91 checks / 0 failures**（含 keep-alive 延迟断言）。
- std/http.z（`#![unsafe]`）：Request/Response/Server、`serve(addr, workers, handler)`（handler
  fn 指针经 `user` ctx 桥接）、`Router`（8 路由 + 4 中间件、静态路径 + 末尾 `:name`、404/405）、
  `std/io.z` 增加 `eprintln/flush`。
- e2e `tests/http/run.sh`：**40 passed / 0 failed × 3 iterations + coexist（HTTP+Channel）**，
  13 项/轮：GET/参数/404/405/POST/keep-alive/chunked/并发 8/413/400/HEAD/SIGTERM/scope 取消；
  3 轮 wall 1.3–3.9s。
- 基准 `benchmarks/http/`（N=1000 keep-alive，honest）：并发1 **5,601.5 req/s，p50 164µs，
  p99 404µs**（修复前 23.0 req/s / 44ms / 48ms）；并发8 184.1 req/s（阻塞池+连接绑定 worker，
  已归因 M3 异步运行时；不设门禁）。
- 限制：阻塞 pthread 池（非 §10.2 异步/C10K）、无 TLS/HTTP2/WS/FastCGI、无流式 body、
  keep-alive 空闲 5s（严于 RFC 30s）、Router 固定容量、无 HTML 模板/XSS 自动转义。

## 附 14：M2-11 可观测性 + M2-12 测试框架（2026-11-06）

- runtime：`zrt_wall_clock_ns`（UNIX ns，非严格单调）、`zrt_random_u64`（非密码学 xorshift64*，
  TLS 播种无锁）、`zrt_static_slot_get/set`（16 个进程级原子槽）、`zrt_str_make`（非 owning
  zstr 视图）；C 自测 **246 checks / 0 failures**。
- std：`log.z`（级别过滤/logfmt/audit）、`metrics.z`（64 槽 counter/gauge/histogram + 8 指数桶 +
  Prometheus 渲染 + 单例 Mutex）、`trace.z`（request-id/x-request-id/Span→histogram）、`obs_rt.z`
  （extern 集中声明）、`test.z`（断言 + 确定性属性测试）。
- e2e：`tests/observability/run.sh` **18/18 × 3 轮**（日志格式、x-request-id 唯一/传播、
  `/metrics` TYPE/counter/histogram、SIGTERM 优雅退出）；`tests/testing/run.sh` **7/7**（默认/
  filter/should_panic/ignore/bench/all_pass/重复稳定）。
- 测试框架：`#[test]/#[should_panic]/#[ignore]/#[bench]`、`z test --bench/--filter/--iters`、
  逐行 ok/FAIL/skip/bench + 汇总行、失败 exit 1；codegen/pipeline 单测覆盖生成结构。
- 验收：`zig build test` 1174 项、`tests/run.sh` 27/27 + 42/42、fmt 116 文件 canonical+parseable、
  runtime 246+91 checks、HTTP e2e 40/40 ×3、code_size PASS、文本/安全基准通过。
- 限制：无 OTLP/Jaeger/labels/日志文件 sink/动态采样；无快照/mock/覆盖率/并行测试；
  属性测试无 shrinking；bench 单端计时不设阈值；全局状态用 runtime static slot 单例。

## 附 15：M2-13（2026-11-06）— 标准库扩展（RFC-0014）

- runtime（+274 checks）：argv 捕获（`zrt_set_args/argc/arg`）、`zrt_env`、`zrt_exit`、
  `zrt_file_read/write/size/exists`（whole-file ≤16MiB，错误码 -4001..-4005）；C 自测 **274/0**
  （含 fork+waitpid exit 码验证）。
- codegen：普通/test-mode main 均 `int main(int argc, char** argv)` + `zrt_set_args`（`-Werror` 0 warning）。
- std：`Vec<T>`/`StringBuilder`/`StrMap`/`I64Map`（线性查找，M3 换开放寻址）、JSON parse/render
  （RFC8259 子集、转义/代理对/深度 128）、time（Instant/ISO8601 UTC/Hinnant）、encoding（hex/base64）、
  rand（拒绝采样/洗牌）、process（argc/arg/env/exit）、fs（read/write/exists/size + FsError）。
- e2e `tests/stdlib_extra/run.sh` **22/22**（args/env/临时文件/JSON/hex/base64/集合/ISO8601 已知
  日期/rand 边界/fs 错误；3 次一致）；`./z test std` 21 passed；全 std 合并 import 无 E0201。
- 验收：`zig build test` 全绿、`tests/run.sh` 27/27+42/42、fmt canonical、HTTP/obs/testing 门禁不变。
- 限制：M2 语言限制导致 API 形态（fs_read 返回 str 视图、write/encoding 用 `*mut u8`）；
  StrMap 线性查找；JSON 缓冲不深释放；无时区库/目录遍历/权限/子进程（M3）。

## 附 16：M2-14（2026-11-06）— §8.4 守卫感知 BCE + LICM-lite + 复核

- codegen：**守卫感知边界消除**（`if (i < @len(xs))` then 分支、`while` 循环体、and 合取、`i>=c` 偏移；赋值/任意调用/分支汇合后事实失效；else/`<=`/`i+1`/调用后保持检查）；**LICM-lite**（不可变集合的 `@len` 提升到循环外，体内 mutation/调用不提升）。
- pipeline：A/B 公平性——runtime `zrt.c` 单独编译对象（不带消融宏），safe/ablated 复用同一 runtime 对象。
- 测量（FULL 11 轮 + stdlib 独立复核）：avg **+19.23%**、worst **k_array_sum +59.03%**、hotspot **k_string_scan +13.72%**（目标 5%/8%/3%，**均未达标**）；checks 147 emitted / 97 eliminated（66%）；三模式 checksum 一致。
- **诚实归因**：6 个 kernel 内层热循环 check 调用为 0（历史 BCE 已消完），safe 与 ablated 的 kernel 生成 C 逐字节相同；差异来自冷代码布局/`z_main` 对齐偏移（±20%~50%、方向不稳定，k_sieve 甚至负开销），**非检查指令开销**。方法学修复（同二进制运行时开关/强制对齐/手写 C 基线）列入 M3。
- 回归：`zig build test` rc=0（1178 项）、`tests/run.sh` 27/27+42/42、code_size PASS（C lines ≤0.45%、二进制 +2.6~2.8% <5%）、HTTP/obs/testing/stdlib_extra 门禁不变。

## 附 17：M2-15（2026-11-06）— §8.4 测量方法学 v2（手写 C 基线，最终结论）

- harness：`benchmarks/safety/kernels/c/*.c` 6 个手写等价无检查 C；`bench_v2.py` + `run.sh` 默认 v2
  （`--legacy` 保留旧驱动）；三变体 safe/ablated/handwritten，同旗标
  （`-O2 -pthread -static -falign-functions=32 -falign-loops=32`）+ 同 runtime 对象，交错 11 轮中位数，
  三模式 checksum 硬校验。
- **最终数据**（safe vs 手写 C）：k_array_sum +59.98%、k_matrix +59.16%、k_string_scan +8.49%、
  k_sort +1.89%、k_struct_loop −1.66%、k_sieve +5.60% → avg **+22.24%**、worst **+59.98%**、
  hotspot **+8.49%**；目标 5%/8%/3% **未达标**（3 次重跑区间 22.24–23.56% / 59.98–64.16% / 4.35–9.04%）。
- **归因**：生成 C 的 `zrt_check_index` 5–6 处 + 热循环 checked 算术 helper（14×`zrt_add_u`/3×`zrt_sub_u`）；
  ablated 相对手写 C 平均仅 +3.64% 底噪 → v2 的 +22% 是真实检查开销，非布局噪声；
  强制 32B 对齐后三变体函数起点 %32=0（证据见 safety-checks §8）。
- 剩余优化（M3）：数据相关累加器/通用区间分析、完整 LICM、CheckedSlice、跨块 CSE；
  quick 模式仅 smoke、不作达标结论。

## 附 18：M2-16（2026-11-06）— §8.4 checked 算术消除（最终优化）

- codegen：索引结果的元素类型值域（`TEXT[i]` 恒 `u8` 0..255 等）进入值域分析，使已证明范围内的
  `sum += xs[i]` / 归纳计数器算术生成**未检查** C 算术；无法证明处仍 checked（负向测试确认语义不变）。
- 最终 v2（手写 C 基线，同旗标/同 runtime/交错 11 轮/checksum 硬校验）：
  safe vs 手写 C = k_array_sum −3.00%、k_matrix +19.92%、k_string_scan +12.67%、k_sort −1.08%、
  k_struct_loop +30.05%、k_sieve +6.75% → **avg +10.88% / worst +30.05% / hotspot +12.67%**；
  目标 5%/8%/3% **仍未达标**，但较 M2-15（+22.24%/+59.98%/+8.49%）平均开销降约 51%。
- ablated vs 手写 C avg +2.99%（底噪）→ 剩余为真实检查开销（inline check + checked 算术）。
- 回归：`zig build test` rc=0（1180 项）、`tests/run.sh` 27/27+42/42、code_size PASS、
  HTTP/obs/testing/stdlib_extra/pkg 门禁不变；safety v2 exit 0。

## 附 19：M2-17（2026-11-06）— §8.4 常量界守卫/trip-count/字段值域（最终优化）

- codegen：常量界守卫事实（`i < C` 对 `[C]T`/`[C][C]T` 维度）；trip-count/归纳范围（含
  `while (p*p < N)` 的 `p<=isqrt(N-1)`）；`% C` 结果值域 + `refineLoopInvariants` 上限 14→64 的
  字段不动点（`cells[i].v=(v+w+i)%1000` → v∈[0,999]）；`m[i][j]` 稳定 base 直接下标（去临时量）。
- v2 最终（手写 C 基线）：k_array_sum −0.72%、k_matrix +20.33%、k_string_scan +8.03%、
  k_sort +0.76%、k_struct_loop **−1.26%**、k_sieve +7.96% → **avg +5.85% / worst +20.33% /
  hotspot +8.03%**；目标 5%/8%/3% 仍差 0.85pp/12.33pp/5.03pp 未达标。
- 逐轮：avg +22.87%（M2-4）→ +22.24%（M2-15）→ +10.88%（M2-16）→ **+5.85%（M2-17）**；
  checks emitted 137→**129**、eliminated 107→**116**（struct/sieve 主函数 0 check）。
- 归因：struct 真实检查开销清零（+30.05%→−1.26%）；matrix/string 剩余 gap 的 safe↔ablated 仅
  +2.5pp/+0.6pp，属 clang 对生成 C 的循环形态差异（未展开 vs 手写 C 2×展开、冷路径调用），
  非检查开销；M3 需调整生成 C 循环形态或基准方法学（safety-checks §9）。
- 回归：`zig build test` rc=0（1182）、run.sh 27/27+42/42、code_size PASS、HTTP/obs/testing/
  stdlib_extra/pkg 不变；safety v2 exit 0。

## 附 20：M2-19（2026-11-06）— `comptime N: usize` 值泛型参数（RFC-0015）

- 契约 v2.0：`TypeRef.int_lit`、`TypeRef.array_param`、`GenericParam.is_comptime`。
- parser/instantiate：`comptime NAME: usize`；整数字面量值实参（`Buf<i32, 4>`/turbofish/显式 init）；
  `[N]T`→array_param；值替换（`[N]T`→`[4]i32`，混合参数按位置）。
- checker（300 tests）：值/类型实参分类校验（E0202）、个数/非 usize（E0500）、未知 N（E0201）；
  mangled 含值（`Buf$i32$4` ≠ `Buf$i32$8`）；泛型函数须显式值实参；方法最小形态。
- codegen（34 tests）：两实例 `z_g_Buf_i32_4`/`z_g_Buf_i32_8`；`[N]T` 字段/`@sizeOf` 正确；
  **M2-19b** 修复 LICM len 提升对 `&generic-aggregate` 的 `(b).len` 错误（统一 `->`）与 hoist temp 复用。
- e2e：`tests/cases/comptime_params.z`（两实例/len/sum/@sizeOf 24 vs 40）+ 负向 5 组；
  `sh tests/run.sh` **28/28 + 47/47 PASS**；fmt 122 文件 canonical；corpus 0 warning。
- 限制：值实参仅 usize 字面量、不可推断、方法自身 comptime 参数、泛型 interface/impl 仍 M3。

## 附 21：M2-20（2026-11-06）— §8.4 范围下标/trip-count checked 加消除（检查消除完成）

- codegen：范围事实→下标边界消除（索引 `[lo,hi]` 且 `0≤lo,hi<len` → 免 `zrt_check_index`；
  覆盖 sieve 全部访问）、`const NAME = <literal>` 常量传播、trip-count→checked 加消除
  （sieve `count += 1`/`checksum += count` 变普通 C 加）；负向（未知 trip/长度不足）保留检查。
- `--stats`：129/116 → **124/121**；array/matrix/string/struct/sieve 主函数区域**0 检查/0 checked
  算术**（仅冷分支 `zrt_print`）；sort 余少量非热点 checked 算术。
- v3 实测（最新完整 11 轮）：array −4.68%、matrix +0.51%、string −3.60%、sort +3.34%、
  struct −0.24%、sieve +41.84%（safe 821.8 vs ablated 1225.6 vs hand 579.4 —— sieve 生成 C 已无
  检查，三变体波动 ±40%+，归因为测量/布局噪声与 `while`/`for` 编译差异，非检查开销）；
  avg +6.19%、hotspot −3.60%（达标）、worst 不稳定。方法学 v4（M2-22）进一步稳定测量。

## 附 22：M2-21（2026-11-06）— 网络客户端与 OTLP 指标导出（RFC-0016）

- runtime（+47 checks）：`zrt_net_connect/send/recv/close/set_timeout`（getaddrinfo、非阻塞
  connect+poll 5s、TCP_NODELAY、send-all、错误码 -4006..-4009）；host+musl 静态 47/0，
  loopback echo/拒绝/无效 host/EOF/超时。
- std：`net.z`（TcpStream+NetError）、`http_client.z`（HTTP/1.1 GET/POST、原始响应、状态码/body
  解析、`Connection: close`）、`otlp.z`（OTLP/HTTP JSON：counter sum + histogram → POST
  `/v1/metrics`，返回状态码、`otlp_export_ok` 判 2xx）；`metrics.z` 增 3 行文本访问器。
- e2e `tests/net/run.sh` **19/19**（3 次逐字节一致）：client GET 200/body、POST echo、404；
  OTLP 假端口明确错误、真实 server 404 状态判定；server SIGTERM rc=0。
- 限制：无 TLS/DNS 缓存/连接池/代理；HTTP 客户端无 chunked 请求/重定向，响应 chunked 不解码；
  OTLP 无 protobuf/gRPC/重试/批量/压缩，gauge 不导出；阻塞 I/O（异步 M3）。

## 附 23：M2-22（2026-11-06）— §8.4 方法学 v4（循环形态对齐 + 稳定性）最终判定

- harness：6 个手写 C 基线循环改为与 Z 生成 C 同形 `while`（功能/checksum 不变）；`bench_v4.py`
  （`taskset -c 0`、warmup 丢弃、21 轮交错中位数+IQR、3 次独立完整测量、checksum 硬校验）。
- 3 次独立测量：avg **+8.24%–+8.86%**、worst k_sieve **+37.17%–+40.67%**、hotspot
  **−0.77%–+0.65%** → **avg/worst 未达标；hotspot 3 次全部达标**（未宣称整体达标）。
- 三变体（63 轮中位数±IQR）：array −6.82%、matrix −0.27%、string −0.29%、sort +3.53%、
  struct +1.24%、sieve **+39.05%**（safe 813.6 vs ablated 1235.1 vs hand 585.1）；5/6 kernel ±7%。
- 归因：sieve 生成 C 主函数已无检查（M2-20），safe 反快于 ablated、IQR 窄 → 剩余差异是
  **生成 C 的结构/可优化性差异**（数组包装/作用域分块/布局），非检查开销；建议 M3 用
  `-fopt-info-vec`/objdump 对比 + 指令级测量（容器无 perf）。
- 回归：safety v4 exit 0；`tests/run.sh` 28/28+47/47；`zig build test` rc=0；code_size PASS。

## 附 24：M2-23（2026-11-06）— 注册表最小协议 + ed25519 签名（RFC-0017）

- 协议（明文 HTTP）：`PUT /packages/<name>/<version>`（Bearer token）、`GET` 包文档、`GET /index/<name>`；
  包文档 {name,version,edition,manifest,files[path,sha256,content_b64],dependencies,signature?,pubkey?}。
- 命令：`publish --registry/--token/--key`、`add --registry [--version/--token/--trust-key]`、
  `update --token/--trust-key`、`keygen [--out]`；`list/verify/sbom/audit/dependencyRoots` 覆盖 registry 项
  （signature_status/pubkey）；锁 `source=registry+http://...`、树哈希、确定性。
- 签名：ed25519；规范化摘要 SHA-256("z-pkg-v1\0" name version edition + 排序文件 path/sha256)；
  信任 `z.pkg [trust] keys` 或 `--trust-key`；unsigned/坏签名/不受信 key 拒绝。
- 缓存：`$Z_PKG_CACHE/<sha256(registry)[0..12]>/<name>-<version>/`（原子 rename）。
- 安全：10s 超时、16MiB 上限、4096 文件、路径穿越拒绝、http only（https 明确 TLS 未实现）。
- 测试：`pkg.zig` **26** 项；e2e `tests/registry/run.sh` **16/16**（python stub：signed publish→add
  verified→跨包 build/run 7/42 ×3；错 token/tamper content/404/tamper signature 拒绝；SIGTERM）。
- 限制：仅扁平 registry 包；TLS/yank/deprecate/重试/代理/私有认证/在线漏洞库 = M3；token 经 argv 可见。

## 附 25：M2-24（2026-11-06）— WebSocket 服务端（RFC 6455 子集，RFC-0018）

- runtime：自包含 SHA-1/base64（RFC 6455 两组向量）、`zrt_http_res_upgrade_ws` +
  `zrt_http_req_take_conn`（立即写 101+headers、转移 fd）、`zrt_ws_send/recv/close`
  （服务端 unmasked 帧；客户端 mask/RSV/FIN/opcode/1MiB 校验；close 1000 echo、协议错误 1002、
  超长 1009）；错误码 WS_PROTOCOL/TOOBIG/IO/CLOSED=-4010..-4013；自测 **54/0**（host+musl，含显式 101 头回归）。
- std/ws.z：`ws_accept`、`ws_upgrade -> Conn`、`Conn.send_text/send_binary/send_ping/recv/close`、
  `WsMsg{opcode,len}`、`WsError`；recv 自动回 pong、close echo 语义；std/http.z 增加
  Request/Response 只读 handle 访问器。
- e2e `tests/ws/run.sh` **13/13**（含显式头路径）（3 次一致）：python raw-socket 客户端握手+Accept 校验、
  masked 文本/二进制 echo、ping→pong、close 1000、>1MiB 拒绝、SIGTERM rc=0。
- 限制：仅服务端；无分片重组/deflate/subprotocol/TLS(wss)；每连接 handler 内阻塞 echo（v1）；
  单消息 ≤1MiB；close code 不透出。

## 附 26：M2-25（2026-11-06）— 泛型 interface/impl/dyn（RFC-0019）

- 契约 v2.1：`InterfaceDecl.generics`、`ImplDecl.interface_args/target_args`；dyn 表示
  `named{"dyn Container", args}`。
- parser（131）：`interface Container<T>`（含 comptime 参数）、`impl Container<i32> for Box<i32>`、
  `dyn Container<i32>`/`?dyn Container<T>`、E0104 形态；instantiate（150）dyn args 替换。
- checker（311）：`instantiateGenericInterface`（mangled `Container$i32`、T 替换、Self 保留、
  method_names 声明序、去重）；impl conformance（Self→目标实例、缺方法/签名 E0202、未知 E0203、
  重复 impl E0704）；dyn 实例名 + dyn_interfaces + E0705/E0706。
- codegen（36）：`z_dyn_Container_i32`/`z_vt_Container_i32`/thunk 每实例独立；emit→zig cc→run；
  `-Werror`；旧 M2-5 dyn 零回归。
- e2e：`tests/cases/generic_interfaces.z`（两不同 T 实例、static/dyn 一致、sizeof 16、dyn 参数）
  → **29/29 正向 + 51/51 负向**；负向 E0500/E0202/E0704/E0706 4 组。
- 限制：interface 方法自身类型参数/关联类型 M3；泛型 base interface 无参不可用；impl 两侧裸标识符。

## 附 27：M2-26（2026-11-06）— TCP/FastCGI/快照/yank/OTLP traces（RFC-0020）

- runtime：`zrt_tcp_listen/accept/listen_close/listen_port`（port 0、5s deadline/NetTimeout、scope
  cancel、accepted fd 5s+TCP_NODELAY；NET_LISTEN=-4014/NET_TIMEOUT=-4015）；自测 **43/0**。
- std/fastcgi.z：FCGI 1.0 响应端（Listener/Conn/read_request/param/body/method/write_stdout/stderr/
  write_end、keep_conn、1MiB 上限）；e2e **10/10**（GET/POST/keep_conn/大 body/坏 version/SIGTERM）。
- std/test.z：`test_snapshot/test_snapshot_i64`（tests/snapshots + Z_UPDATE_SNAPSHOTS、name 安全）；
  tests/testing **11/11**（匹配/篡改/删除/update/非法 name）。
- pkg.zig：`z pkg yank/deprecate --registry --token`（协议 POST yank/deprecate、index 新字段、
  add/update 永不选 yanked、deprecated 警告、cache meta 刷新）；pkg 单测 **28**、registry e2e **26/26**。
- std/trace.z + otlp.z：64 span 环形缓冲（dropped）、`otlp_build_traces/otlp_export_traces`
  （traceId 32hex/spanId 16hex/status/request_id，POST /v1/traces）；e2e **13/13**。
- 限制：TLS/HTTP2/FastCGI multiplex、WebSocket 客户端/分片/deflate、OTLP protobuf/父子 span/批量、
  快照 diff/自动接受、undeprecate/allow-yanked = M3。

## 附 28：M2-27（2026-11-06）— UTF-8 最小支持 + C10K 探针（RFC-0021）

- std.text：`text_utf8_validate`（RFC 3629 严格）、`text_utf8_len`（非法→0）、`text_utf8_decode_at`、
  `text_utf8_encode`、`text_utf8_next/prev_boundary`、`text_is_ascii`、`text_count_codepoint`；
  std/text.z 7 tests；stdlib_extra 新增 7 项 UTF-8 断言（**29/29**，3 次稳定）。
- C10K 探针 `benchmarks/http/client_many.py`（诚实）：close 模式 1000 并发 1000/1000 成功
  （p50 1.52ms/p99 5.08ms）、10000 总连接 10000/10000；keepalive 500 并发 workers=4 失败
  2310/5000、workers=32 0 失败；1000 连接批次 workers=32 仍失败 810/10000 → **§10.2 C10K 未达成**
  （阻塞工作池/每连接绑定 worker/无 epoll；M3 改进路径见 results.md）。
- 回归：`./z test std` 26、run.sh 29/29+51/51、fmt canonical、http 基准 rc=0。
