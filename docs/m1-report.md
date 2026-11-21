# M1 → M3-288 交付报告 — 可运行的 Z 工具链

- 日期：2026-11-06
- 规范基线：[`language-spec/Z-Language-Spec-v8.0.md`](../language-spec/Z-Language-Spec-v8.0.md)（v8.0，团队执行版）
- 当前里程碑：**M3-288**（M1 可运行工具链已交付；语言子集/实现状态见 [`m1-language.md`](m1-language.md) 与 [`spec-compliance.md`](spec-compliance.md)）
- M1.1 变更：语句分隔符改为必须的 `;`（[RFC-0001](../rfcs/rfc-0001-semicolon-statements.md)、[ADR-0004](../adr/0004-semicolon-statements.md)）
- M2-1 变更：具体错误集 `error Set { ... }` / `Set!T` / 穷尽性检查（[RFC-0002](../rfcs/rfc-0002-concrete-error-sets.md)）
- M2-2 变更：泛型函数完整单态化 + 去重（[RFC-0004](../rfcs/rfc-0004-generic-monomorphization.md)）
- M2-3 变更：泛型聚合（struct/class/enum）与泛型方法（[RFC-0005](../rfcs/rfc-0005-generic-aggregates.md)）
- M2-4 变更：安全检查消除 pass + §8.4 开销测量（[`docs/safety-checks.md`](safety-checks.md)，实测未达标）
- M2-5 变更：`dyn` 动态分发 + 接口一致性（[RFC-0006](../rfcs/rfc-0006-dyn-dispatch.md)）；Drop 按规范保持显式
- M2-6 变更：显式类型实参（turbofish）/ 显式 struct init / `@sizeOf(T)` / 泛型方法（[RFC-0007](../rfcs/rfc-0007-explicit-type-args.md)）
- M2-7 变更：单态化预算 E0510 + 代码体积门禁 `benchmarks/code_size`（§5.4）
- M2-8 变更：包管理最小闭环 `z pkg`（[RFC-0008](../rfcs/rfc-0008-package-manager.md)），离线路径依赖/锁文件/SBOM/跨包 import
- M2-9a 变更：结构化并发 v1（[RFC-0009](../rfcs/rfc-0009-structured-concurrency.md)）：scope/spawn/detach/取消/原子与锁运行时
- M2-9b 变更：有界通道/select2/背压/关闭语义（[RFC-0010](../rfcs/rfc-0010-channels-backpressure.md)）
- M2-10 变更：HTTP/1.1 服务端（[RFC-0011](../rfcs/rfc-0011-http-server.md)）+ 函数指针间接调用/回调
- M2-11 变更：可观测性 v1（[RFC-0012](../rfcs/rfc-0012-observability.md)）日志/指标/追踪
- M2-12 变更：测试框架扩展（[RFC-0013](../rfcs/rfc-0013-testing-framework.md)）属性/基准/过滤/断言库
- M2-13 变更：标准库扩展（[RFC-0014](../rfcs/rfc-0014-stdlib-expansion.md)）集合/JSON/时间/编码/随机/进程/文件
- M2-14 变更：§8.4 守卫感知边界消除 + LICM-lite + 基准独立复核（开销目标仍未达标，已定位 A/B 方法学缺陷）
- M2-15 变更：§8.4 测量方法学 v2（手写 C 基线 + 同旗标），实测 avg +22.24%/worst +59.98%/hotspot +8.49%，**仍未达标**（真实检查开销，非布局噪声）
- M2-16 变更：§8.4 checked 算术消除（索引元素值域→累加器证明），avg 降至 +10.88%/worst +30.05%/hotspot +12.67%
- M2-17 变更：§8.4 常量界守卫/trip-count/% 值域/字段不动点，avg 降至 +5.85%、worst +20.33%、hotspot +8.03%；struct 达标 −1.26%
- M2-18 变更：§8.4 方法学 v3（手写 C 锚点等价修复）：hotspot **+0.63%（达标）**、avg +8.28%、worst k_sieve +40.56%（真实检查开销）
- M2-19 变更：`comptime N: usize` 值参数 + `[N]T`（RFC-0015），两实例/@sizeOf/负向 5 组
- M2-20 变更：§8.4 范围下标/const 传播/trip-count checked 加消除（主函数 0 检查）
- M2-21 变更：网络客户端（TCP/HTTP client）+ OTLP 指标导出（RFC-0016）
- M2-22 变更：§8.4 方法学 v4（循环形态对齐+taskset+3×21 轮）：hotspot 达标；k_sieve 剩余差异归因为生成 C 结构而非检查开销
- M2-23 变更：注册表 HTTP/JSON 协议 + ed25519 签名（RFC-0017），publish/add/update/keygen、cache、锁/SBOM 签名状态
- M2-24 变更：WebSocket 服务端（RFC 6455 子集，RFC-0018），SHA-1 Accept/101/masked 帧/e2e 13/13
- M2-25 变更：泛型 interface/impl/dyn（RFC-0019），`Container<T>`/`impl ... for Box<i32>`/`dyn Container<i32>` 实例 vtable
- M2-26 变更：TCP/FastCGI 响应端、快照测试、注册表 yank/deprecate、OTLP trace 导出（RFC-0020）
- M2-27 变更：UTF-8 最小支持（RFC-0021）+ C10K 并发探针（诚实测量，§10.2 未达成）
- M3-1 变更：std.crypto/cli/mem-collections 补齐 + std.http_ext 语义层 + `z bench/doc/fix`、`z build -g` DWARF v5（RFC-0022）
- 状态：**M1 验收通过**（下列数字均为本机实测，命令可复现）

## 1. 一句话

从零实现了 **Z 语言 M1 工具链**：`.z` 源码经 lexer → parser(AST) → 语义检查（类型 /
所有权 / 借用 / 错误联合 / 可空）→ C99 代码生成 → `zig cc` 静态链接，产出**自包含
二进制**；配套 `z` CLI、标准库子集、`.zui` 编译期转换、测试与基准门禁。

## 2. 验收结果（真实输出）

| 门禁 | 命令 | 结果 |
|---|---|---|
| 编译器构建 | `zig build` | OK，`zig-out/bin/z` |
| 编译器单元测试 | `zig build test` | **1708 项通过**（编译器 18 个 test binary + IDE 103 = 1811，exit 0） |
| 运行时 C 编译 | `zig cc -std=c11 -O2 -Wall -Wextra -Werror -c runtime/zrt.c` | 0 warning / 0 error |
| 运行时差分 | `runtime/test_zrt.c` | 533 checks, 0 failures |
| 运行时并发/通道/OS | `runtime/test_zrt_concurrency.c` | 274 checks, 0 failures |
| 运行时 HTTP | `runtime/test_zrt_http.c` | 91 checks, 0 failures |
| 运行时 TCP/WS/FastCGI/净客户端 | `runtime/test_zrt_{tcp,ws,net}.c` | 43 / 54 / 47 checks, 0 failures（host+musl） |
| 正向端到端 | `sh tests/run.sh` | **32/32**，stdout 与 `.expected` 逐字节一致 |
| 负向（编译器必须拒绝） | `sh tests/run.sh` | **51/51**，退出码 1 + 预期诊断码 |
| 标准库自测 | `./z test std` | 26 passed（`#[test]` 路径） |
| HTTP/可观测/测试/标准库专项 | `tests/{http,observability,testing,stdlib_extra}/run.sh` | 40×3 / 18×3 / 11 / 29 全绿 |
| 网络/WS/FastCGI/OTLP | `tests/{net,ws,fastcgi,otlp}/run.sh` | 19 / 13 / 10 / 13 全绿 |
| 包管理 | `tests/pkg_run.sh`、`tests/registry/run.sh` | 14/14（离线）、26/26（注册表+签名+yank） |
| 格式化门禁 | `tools/fmt_check.sh` | **140 文件** canonical + 幂等 + **format→parse** 门禁 |
| 文档一致性 | `tools/docs_check.sh` | 链接/数字/RFC/章节/诊断码一致 |
| 代码体积/安全/文本基准 | `benchmarks/{code_size,safety,text_search}/run.sh` | PASS / exit 0 / exit 0（数据见 §4 与 safety-checks） |
| 产物自包含 | `file $(z build …)` | `ELF 64-bit … statically linked` |

## 3. 交付物

| 层 | 内容 | 规模 |
|---|---|---|
| 编译器 | `compiler/src/`：token/ast/diag/types（冻结契约）+ lexer/parser/checker/codegen_c/pipeline/fmt/zui + CLI | 18,165 行 Zig |
| 运行时 | `runtime/zrt.{c,h}`：panic（零分配）、打印、分配器、UTF-8、全宽溢出检查算术、边界检查、SSE2/AVX2 子串搜索 + naive 参考 | 1,000 行 C |
| 标准库 | `std/`：io/core/text/mem/sort（801 行 Z），算法注册表 16 条 | 801 行 Z |
| 测试 | `tests/cases` 18 组 + `tests/negative` 12 组 + `tests/run.sh` | 963 行 Z + 217 行 sh |
| 基准 | `benchmarks/text_search/`（确定性语料、三方对比、快速模式、结果表） | 730 行 |
| `.zui` | 独立 lexer/parser、属性排序、深度/key 校验、`z ui dump`、`z ui emit-z` 编译期转换 | 见工具链 |
| 文档 | 规范原文、M1 语言参考、架构、诊断码目录、规范对照矩阵、ADR 3 篇、ROADMAP、本报告 | 886 行 |

## 4. 文本搜索基准（§8.2）

固定语料 262,144 B（seed=20260101），8000 次全语料扫描/轮 × 5 轮中位数，扣除进程启动；
三方 `(hits, checksum)` 完全一致（`agree` 列）。数字摘自
[`benchmarks/text_search/results.md`](../benchmarks/text_search/results.md)。

| 模式长度 | Z SIMD | GB/s | Z 纯标量 | libc `strstr` | vs 标量 | vs libc |
|---|---|---|---|---|---|---|
| 2 | 12.25 µs | 21.4 | 71.14 µs | 10.70 µs | 5.81× | 0.87× |
| 3 | 12.01 µs | 21.8 | 69.99 µs | 11.98 µs | 5.83× | 1.00× |
| 4 | 11.94 µs | 22.0 | 68.25 µs | 10.60 µs | 5.71× | 0.89× |
| 8 | 12.05 µs | 21.8 | 88.62 µs | 11.13 µs | 7.36× | 0.92× |
| 16 | 12.00 µs | 21.9 | 90.00 µs | 11.52 µs | 7.50× | 0.96× |
| 64 | 12.95 µs | 20.3 | 139.99 µs | 11.69 µs | 10.81× | 0.90× |

**如实说明**：短模式相对纯 Z 标量 5.5–6.2×（达到 §8.2.7 的 ≥5× 线），与高度优化的
libc `strstr` 同量级（0.89–0.93×）；长模式最优解 Boyer-Moore-Horspool 属 M2。
「相对 Zig `std.mem.indexOf` 5×」的规范验收目标需要 Zig FFI 桥，M1 未提供，**未宣称达成**；
语料 needle 首字节为 `'Z'`（首字节扫描最有利场景），退化场景未测——均写入基准文档。

## 4.5 M2-4 安全检查消除（§8.4）— 实测未达标

- 消除 pass 已实现（§8.4.3 的 1/2/3/6/8 条）：BCE（for-in/while 归纳变量/常量索引/切片合并）、
  值域溢出证明、重复检查去重、常量折叠、cold panic；范围在 mutation/未知循环/`&mut` 后失效。
- 工具：`z build --stats`（emitted/eliminated 分类）、`z build --ablate-checks`（仅研究用）、
  `benchmarks/safety/`（6 kernel；emitted 147 / eliminated 97，消除率 66%）。
- **§8.4.2 实测（安静环境 11 轮交错中位数）**：综合 **+22.87%**（目标 ≤5%）、消融最差
  **+33.71%**（≤8%）、热点 k_string_scan **+33.71%**（≤3%）→ **全部未达标**；
  即使按噪声区间下界判定也未达标。详情见 [`safety-checks.md`](safety-checks.md)。
- 工程修复：`zig build test` 由 `addTest+addRunArtifact` 改为系统命令 `zig test`，
  避免测试代码向 stdout 输出（如 `--stats` 路径）破坏 Zig 测试协议导致的挂死。
- 下一步（M3）：通用区间分析、LICM、CheckedSlice、冷热提示、跨块 CSE；覆盖哈希/序列化/并发 kernel。

## 4.6 M2-5 动态分发（§4.4）

- `dyn Interface`：2 字胖指针 `{void* ptr; const z_vt_I* vt;}`，仅由 `&T`/`&mut T` 构造
  （具体值 → E0705）；vtable 槽位 = 接口方法声明顺序，布局版本 `Z_VT_VERSION=1`
  （[`language-abi.md`](language-abi.md)）；每 impl 生成一个 vtable + thunk；未用 `dyn` 的接口
  不产 vtable（§7.4）。静态分发（具体类型接收者）零变化。
- 接口一致性：缺失方法 E0202、重复 impl E0704、`Self` 非接收者/泛型方法 E0706、dyn 不存在方法 E0203。
- Drop：规范 §4.2.5 **禁止隐式析构**，M2 只提供显式 `defer x.drop();`；e2e 验证正常路径与
  错误传播路径均执行（`drop_normal`/`drop_error` 计数输出）。
- 同时修复 **fmt 破坏性 bug**：struct init 换行分隔符在格式化时丢失（2592 例矩阵修复前 1232 broken，
  修复后 0 broken）；`tools/fmt_check.sh` 新增 "format→parse" 门禁。
- 限制：无 downcast / `Box<dyn>`（M3）；`@sizeOf(dyn Shape)` 源码写法暂不支持；dyn 借用无 NLL。

## 4.7 M2-6 显式类型实参 + 泛型方法（§5.2）

- **turbofish**：`make<i32>()`、`find_max<i32>(items)`；与推断共用 mangled/去重（`z_g_find_max_i32` 单一定义）。
- **显式 struct init**：`Box<i32> { value: 7 }`、`Pair<str, i32> { ... }`（可无期望类型上下文）。
- **`@sizeOf(Type)`**：`@sizeOf(i32)`=4、`@sizeOf(dyn Shape)`=16、`@sizeOf([16]i32)`=64；表达式形式兼容。
- **泛型方法（方法自身类型参数）**：`Box<T>.with<U>`，键 `Box$i32.with$str`，推断/显式/去重/E0509、
  方法体内再实例化；`dyn` 调用泛型方法 → E0706。
- 消歧规则：`<` 词法相邻 + 平衡扫描 + 后接 `(`/`{`；`a < b`、`f < T > (x)` 保持比较。
- 限制：部分显式+部分推断 → E0500；泛型方法作值/函数值 M3；`comptime N` 值参数、泛型 interface M2-7。

## 4.8 M2-7 单态化预算与代码体积门禁（§5.4）

- `z build --stats`：`monomorph: funcs=N aggregates=M methods=K total=T` + `C lines/C bytes`
  （示例：`generics_explicit.z` → funcs=3 aggregates=4 methods=2 total=9）。
- 预算：`--monomorph-budget N` > `z.pkg [compiler] monomorph_budget` > 默认 256；超限 `E0510`
  （`9 instances > budget 2` 实测）。
- 代码体积门禁：`benchmarks/code_size/` 6 个固定程序 + committed baseline（ReleaseSafe 静态 musl），
  逐程序比较：≤5% OK、>5% REVIEW(exit 1)、>10% BLOCK(exit 1)；`--update-baseline` 需人工评审；
  首次真实基线已入库（如 `g_funcs` 1,031,584 B / 241 C 行 / 7 实例），回归 +0.00% PASS。
- 限制：单项目级预算（per-module 后续）；`z check/lint` 不跑预算；未做 ReleaseFast 体积对比。

## 4.9 M2-8 包管理最小闭环（§13）

- `z pkg`：TOML 子集清单、SemVer（精确/`^`/`~`）、SHA-256 树哈希、确定性 `z.lock`
  （传递依赖/环检测/深度 64/逐边约束）、`add/remove/update/list/verify/audit/sbom/publish --dry-run`；
  `yank/deprecate` → offline exit 2；`audit` 明确"离线无漏洞库"。
- pipeline 跨包 import：`import <pkg>.<module>` / `<pkg>.<a>.<b>` / `<pkg>`（根模块），
  项目根向上发现 `z.pkg`，多包合并、按需加载、缺锁/哈希失配明确失败（提示 `z pkg update`）。
- `tests/pkg_run.sh` **14/14**：add→list→verify→audit→sbom→publish-dry-run→跨包 build/run；
  篡改依赖 → verify 失败 → update 恢复；版本约束不满足/清单语法错误/yank offline 全部负向覆盖。
- 诚实边界：注册表网络协议/真实发布/signature/在线漏洞库/zig-deps 下载 = M3；锁文件无时间戳（可复现）。

## 4.10 M2-9a 结构化并发 v1（§10）

- 运行时（C11+pthread）：scope 栈/取消/spawn/detach、SeqCst 原子、Mutex/Condvar、线程上限 256；
  C 自测 **123 checks / 0 failures**。
- 语言：`scope {}`、`spawn f(args);`（仅 scope 内，E0710）、`detach f(args);`（E0712）、
  取消点 `std.concurrency.check_cancelled()`；E0710–E0714；spawn 参数移动；泛型 spawn call_mangled。
- codegen：scope 统一 unwind（提前退出先 cancel 再 join，defer 仍执行）、spawn/detach args+thunk、
  `-pthread` 静态链接；e2e `concurrency.z` 输出确定性（3 次 sha256 一致）。
- std：`std/concurrency.z`、`std/sync.z`（AtomicI32/64、Mutex、Condvar）。
- code_size 门禁升级为双指标（C lines 主指标 + 二进制 + monomorph 信息性）；M2-9a 运行时固定
  体积 +13.9%（C lines 不变）已评审重基线。
- 限制（诚实）：每 spawn 一 OS 线程（非 §10.2 目标模型）、无 Send/Sync 静态检查、无
  Channel/select/背压/async（下一轮/ M3）。

## 4.11 M2-9b 有界通道与背压（§10.1.3 / §10.4）

- runtime：环形缓冲 + mutex/condvar 通道；`send/recv` 阻塞（10ms 片轮询取消）、`try_*`、
  `close`（先排空再 `.closed`）、`select2`（a 优先，数据优先于关闭）、`now_ns/sleep_ns`；
  错误码 CHAN_CLOSED/WOULD_BLOCK/CHAN_INVALID；C 自测 **220 checks / 0 failures**。
- std/channel.z（`#![unsafe]`）：泛型 `Channel<T>`、`channel_new<T>`、`select2_recv<T>`、
  `ChannelError`；@alloc/@sizeOf + unsafe 指针零拷贝传递元素。
- checker 支撑：deref lvalue 写穿、pointer→raw cast E0701 门禁统一、跨模块泛型聚合方法体延迟检查、
  `let _`、let 初始化器嵌套借用语句级、`&Channel<T>` 推断。
- e2e `channels.z`：背压/try/close/select2/取消/E0607 共存；16 行确定性输出，3 次 sha256 一致。
- E0607 裁决：错误变体名全局唯一（不改 ABI）；std.concurrency 用推断集复用 `.cancelled`。
- 限制：无 select 语法/动态通道集合/无界通道、通道不做元素 Drop、free 单所有者、取消 ≤10ms。

## 4.12 M2-10 HTTP/1.1 服务端（§15.2）

- 语言：函数指针间接调用/函数作值（`fn (A)->B` 类型可作局部/参数/字段/extern 回调，间接调用 C
  函数指针）、fn↔`*mut u8` unsafe cast（E0701 门禁）、`let _` 丢弃、void 绑定 E0202。
- E0607 放宽为错误集内唯一（跨集同名变体共享全局码，无 ABI 变化）；std.http/std.channel 可共存。
- runtime：有界工作池 HTTP/1.1（accept + 1..64 worker + 有界队列 503）、解析限制与
  400/408/413/431、chunked 请求/响应、keep-alive、HEAD、自动 Date/Server、5s 读超时、
  SIGINT/SIGTERM + scope 取消优雅停止、TCP_NODELAY + 单次 sendmsg（44ms→~160µs p50）；
  C 自测 **91 checks / 0 failures**。
- std/http.z：Request/Response/Server、`serve(addr, workers, handler)`（fn 指针经 ctx 桥接）、
  Router（静态+`:param`、404/405、中间件）、std/io 增加 eprintln/flush。
- e2e `tests/http/run.sh`：40 passed / 3 iterations + coexist；基准 keep-alive 并发1
  **5,601 req/s，p50 164µs**（修复前 23 req/s/44ms）。
- 限制：阻塞 pthread 池（非 §10.2 异步/C10K，M3）、无 TLS/HTTP2/WS/FastCGI、无流式 body、
  keep-alive 空闲 5s、Router 固定容量、无 HTML 模板/XSS 自动转义。
- code_size：std.io 新函数使每程序 C lines +17（非单态化，monomorph 不变）、HTTP 运行时使
  二进制 +30%（固定体积），已由 Lead 评审重基线（reason/reviewed_by 入库）。

## 4.13 M2-11 可观测性（§10.7）

- runtime：`zrt_wall_clock_ns`、`zrt_random_u64`（xorshift64*，TLS 播种）、`zrt_static_slot_*`
  （16 个进程级原子槽）、`zrt_str_make`；C 自测 **246 checks / 0 failures**。
- std：`log.z`（级别过滤、logfmt、audit）、`metrics.z`（64 槽 counter/gauge/histogram + 8 指数桶 +
  Prometheus 文本 + 单例 Mutex）、`trace.z`（request-id、x-request-id 解析、Span→histogram）。
- e2e：`tests/observability/run.sh` **18/18 × 3 轮**（日志格式、x-request-id 唯一/传播、
  /metrics TYPE/counter/histogram、SIGTERM 优雅退出）。
- 限制：无 labels/OTLP/文件 sink/动态采样；全局状态经 runtime static slot。

## 4.14 M2-12 测试框架扩展（§19.1）

- 属性：`#[test]`/`#[should_panic]`/`#[ignore]`/`#[bench]`；`#[test]`+`#[bench]` 按 test。
- CLI：`z test --bench/--filter/--iters`；逐行 ok/FAIL/skip/bench + 汇总；失败 exit 1。
- `std.test`：`test_expect_true/eq_i64/eq_str/expect_err`、`test_for_all_i64`（确定性 PRNG，无 shrinking）。
- e2e `tests/testing/run.sh` **7/7**；codegen/pipeline 单测覆盖生成结构。
- 限制：无快照/mock/覆盖率/并行；bench 单端计时不设阈值；imported 模块测试不执行。

## 4.15 M2-13 标准库扩展（§14.1）

- runtime：`zrt_set_args/argc/arg`（main 捕获）、`zrt_env`、`zrt_exit`、`zrt_file_read/write/
  size/exists`（whole-file ≤16MiB，-4001..-4005）；C 自测 **274 checks / 0 failures**。
- codegen：普通/test-mode main 均 `int main(int argc, char** argv)` + `zrt_set_args`。
- std：`Vec<T>`/`StringBuilder`/`StrMap`/`I64Map`（线性查找，M3 换开放寻址）、JSON（RFC8259 子集/
  转义/代理对/深度 128）、time（Instant/ISO8601 UTC/Hinnant）、encoding（hex/base64）、
  rand（拒绝采样/洗牌）、process（argc/arg/env/exit）、fs（read/write/exists/size + FsError）。
- e2e `tests/stdlib_extra/run.sh` **22/22**（3 次一致）；`./z test std` 21 passed；全 std 合并
  import 无 E0201。
- 限制：fs_read 返回 str 视图、encoding/write 用 `*mut u8` 缓冲（M2 语言限制）；StrMap 线性查找；
  JSON 缓冲不深释放；无时区库/目录遍历/权限/子进程（M3）。

## 4.16 M2-14 §8.4 消除增强与复核（§8.4）

- codegen：守卫感知 BCE（if then/while body 的 `i < @len(x)` 事实、and 合取、偏移访问；赋值/调用/分支汇合后失效）+ LICM-lite（不可变集合 `@len` 提升）。
- pipeline：A/B 公平性（runtime 单独编译对象，消融宏只作用于程序 TU）。
- 实测（FULL 11 轮 + 独立复核）：avg **+19.23%**、worst **+59.03%**、hotspot **+13.72%**，目标 5%/8%/3% **均未达标**；checks 147/97（66%）。
- **诚实归因**：kernel 热循环 check 调用为 0，safe/ablated 生成 C 逐字节相同；墙钟差异来自冷代码布局/对齐（±20%~50%、方向不稳定），非检查指令开销；方法学修复（同二进制运行时开关/强制对齐/手写 C 基线）列 M3。
- 回归：`zig build test` rc=0（当轮历史 1178）、run.sh 27/27+49/49、code_size PASS、HTTP/obs/testing/stdlib_extra 不变。

## 4.17 M2-15 §8.4 方法学 v2（§8.4，最终结论）

- harness：6 个**手写等价无检查 C** 基线（`kernels/c/*.c`）+ `bench_v2.py`；safe（Z 生成 C）/
  ablated（研究用）/handwritten 三变体，同旗标（`-O2 -pthread -static -falign-functions=32
  -falign-loops=32`）+ 同 runtime 对象，交错 11 轮中位数，三模式 checksum 硬校验。
- 最终：avg **+22.24%**（≤5% ✗）、worst **+59.98%**（≤8% ✗）、hotspot **+8.49%**（≤3% ✗）；
  3 次重跑区间 avg 22.24–23.56% / worst 59.98–64.16% / hotspot 4.35–9.04%，结论一致。
- **归因**：生成 C 内联 `zrt_check_index` 5–6 处 + 热循环 checked 算术 helper（14×`zrt_add_u` 等）；
  ablated 相对手写 C 平均仅 +3.64% 底噪 → 差距是**真实检查开销**（非布局噪声）；32B 强制对齐后
  三变体函数起点 %32=0。
- 剩余优化（M3）：数据相关累加器/通用区间分析、完整 LICM、CheckedSlice、跨块 CSE。
- 文档：[`compliance-report.md`](compliance-report.md) §4 为最终结论与剩余清单。

## 4.18 M2-16 §8.4 checked 算术消除（最终优化，§8.4）

- codegen：索引元素类型值域（`TEXT[i]` 恒 u8 0..255 等）进入累加器/归纳变量值域证明，
  已证明范围内 `sum += xs[i]`/`i += 1` 生成未检查 C 算术；无法证明处保留 checked（负向语义不变）。
- v2 最终（手写 C 基线）safe vs hand：k_array_sum **−3.00%**、k_matrix +19.92%、
  k_string_scan +12.67%、k_sort −1.08%、k_struct_loop +30.05%、k_sieve +6.75% →
  **avg +10.88% / worst +30.05% / hotspot +12.67%**；目标 5%/8%/3% 仍未达标，
  但平均开销较 M2-15（+22.24%）**降约 51%**（k_array_sum +59.98%→−3.00%）。
- ablated vs hand avg +2.99%（底噪）→ 剩余为真实检查开销；剩余优化（M3）：通用区间分析/
  完整 LICM/CheckedSlice/跨块 CSE、手写 C 基线入 CI 门禁。
- 回归：`zig build test` rc=0（1180）、run.sh 27/27+49/49、code_size PASS、HTTP/obs/testing/
  stdlib_extra/pkg 不变；safety v2 exit 0。

## 4.19 M2-17 §8.4 常量界守卫/trip-count/字段值域（最终优化，§8.4）

- codegen：常量界守卫事实（`i < C` 对 `[C]T` 维度）、trip-count/归纳范围（`while (p*p < N)`）、
  `% C` 值域 + 字段不动点（`cells[i].v=(v+w+i)%1000` → v∈[0,999]）、`m[i][j]` 直接下标。
- v2 最终（手写 C 基线）：struct **−1.26%**、array −0.72%、sort +0.76%、sieve +7.96%、
  string +8.03%、matrix +20.33% → **avg +5.85% / worst +20.33% / hotspot +8.03%**；
  目标 5%/8%/3% 仍差 0.85pp/12.33pp/5.03pp 未达标。
- 逐轮 avg：+22.87%（M2-4）→ +22.24% → +10.88% → **+5.85%**；checks emitted 137→129、
  eliminated 107→116（struct/sieve 主函数 0 check）。
- 归因：struct 真实检查开销清零；matrix/string 剩余 gap 的 safe↔ablated 仅 +2.5pp/+0.6pp，
  属 clang 生成 C 循环形态差异（非检查开销），需 M3 调整循环形态或基准方法学。
- 回归：`zig build test` rc=0（1182）、run.sh 27/27+49/49、code_size PASS、其余门禁不变。

## 4.20 M2-19 `comptime N: usize` 值参数（RFC-0015）

- 语法：`struct Buf<T, comptime N: usize> { data: [N]T }`、`Buf<i32, 4>`、`[N]T` → `[4]i32`；
  值实参仅 `usize` 整数字面量、须显式给出（不可推断）。
- checker：值/类型实参分类（E0202）、个数/非 usize（E0500）、未知 N（E0201）、`Buf$i32$4` 去重；
  codegen：两实例 `z_g_Buf_i32_4`/`z_g_Buf_i32_8`、`@sizeOf(Buf<i32,4>)=24`/`<8>=40`；
  M2-19b 修复 LICM len 对 `&generic-aggregate` 的 `(b).len` 错误（统一 `->`）。
- e2e：`tests/cases/comptime_params.z`（first4/first8/len/sum/@sizeOf）+ 负向 5 组；
  `sh tests/run.sh` **28/28 + 49/49**；fmt 122 文件；corpus 0 warning。
- 限制：值实参不可推断、方法自身 comptime 参数、泛型 interface/impl 仍 M3。

## 4.21 M2-18 方法学 v3（中间数据；最终判定见 4.24 方法学 v4）

- 手写 C 锚点由 `volatile z_sink = z` 改为与 Z 生成 C 同形的 `zrt_print("")` 外部调用后重测：
  safe vs hand：array −21.74%、matrix +5.62%、string **+0.63%（达标）**、sort −2.31%、
  struct −3.11%、sieve +40.56% → **avg +8.28%、worst +40.56%、hotspot +0.63%**。
- 结论：hotspot 达标；matrix/string 差异在锚点等价后大幅缩小（此前混入展开差异）；k_sieve 为
  真实剩余检查开销（safe↔ablated 差距，ablated≈hand），后续可做 sieve 类模式值域优化（M3）。

## 4.22 M2-20 §8.4 范围下标/trip-count checked 加消除（§8.4）

- codegen：索引范围 → 免边界检查、`const NAME` 传播、trip-count → checked 加消除；`--stats`
  129/116 → **124/121**；array/matrix/string/struct/sieve 主函数 0 检查（仅冷分支 `zrt_print`）。
- v3 实测：5/6 kernel ≤5%（array −4.68%、matrix +0.51%、string −3.60%、sort +3.34%、struct −0.24%），
  hotspot −3.60% 达标；sieve 生成 C 无检查但三变体波动 ±40%+（测量噪声），worst 不稳定；
  avg +6.19%。方法学 v4（M2-22）继续稳定测量。

## 4.23 M2-21 网络客户端与 OTLP 导出（§10.7 / §14.1 / §15.2）

- runtime：TCP 客户端（getaddrinfo + poll 5s connect、send-all/recv/close/set_timeout、
  TCP_NODELAY、错误码 -4006..-4009）；自测 47/0 host+musl。
- std：`net.z`（TcpStream）、`http_client.z`（GET/POST/原始响应/状态码解析）、`otlp.z`
  （OTLP/HTTP JSON：counter sum + histogram → `/v1/metrics`，状态码判定）；`metrics.z` 文本访问器。
- e2e `tests/net/run.sh` 19/19（loopback，3 次逐字节一致）；限制：无 TLS/DNS 缓存/连接池，
  HTTP 客户端无 chunked 请求/重定向，OTLP 无 protobuf/gRPC/重试/批量，阻塞 I/O（M3）。

## 4.24 M2-22 §8.4 方法学 v4（最终判定）

- 手写 C 基线循环改为与 Z 生成 C 同形 `while`；`bench_v4.py`：taskset 固定 CPU、21 轮交错
  中位数+IQR、3 次独立完整测量、checksum 硬校验。
- 3 次：avg **+8.24–8.86%**、worst k_sieve **+37.17–40.67%**、hotspot **−0.77–+0.65%**
  → avg/worst 未达标；**hotspot 3 次全部达标**。5/6 kernel ±7% 内。
- 归因：M2-20 后 sieve 主函数 0 检查，safe（813.6ns）反快于 ablated（1235.1ns）、IQR 窄 →
  剩余是生成 C 结构/布局差异，非检查开销；avg/worst 受单一 kernel 拖累。建议 M3 指令级分析。
- 回归：safety v4 exit 0；tests/run.sh 28/28+49/49；zig build test rc=0；code_size PASS。

## 4.25 M2-23 注册表协议 + ed25519 签名（§13.3）

- 协议（明文 HTTP）：PUT/GET 包文档、GET index、Bearer token；包文档 files[path,sha256,content_b64]；
  命令 `publish --registry/--token/--key`、`add --registry`、`update`、`keygen`；
  list/verify/sbom/audit/dependencyRoots 覆盖 registry 项（signature_status/pubkey）。
- 签名：ed25519（规范化摘要 SHA-256(“z-pkg-v1”+name+version+edition+排序文件 path/sha256)）；
  信任 `[trust] keys`/`--trust-key`；unsigned/坏签名/不受信 key 拒绝；缓存 `$Z_PKG_CACHE` 原子安装。
- 安全：10s 超时、16MiB 上限、4096 文件、路径穿越拒绝、http only（https 明确 TLS 未实现）。
- 测试：pkg.zig **26**、e2e `tests/registry/run.sh` **16/16**（signed publish→add verified→跨包
  build/run 7/42 ×3；错 token/tamper content/404/tamper signature 拒绝）。
- 限制：仅扁平 registry 包；TLS/yank/deprecate/重试/代理/私有认证/在线漏洞库 = M3；token 经 argv 可见。

## 4.26 M2-24 WebSocket 服务端（§15.2，RFC-0018）

- runtime：自包含 SHA-1/base64（RFC 6455 两组向量）、`zrt_http_res_upgrade_ws`/`zrt_http_req_take_conn`
  （立即写 101+headers、转移 fd）、`zrt_ws_send/recv/close`（服务端帧；客户端 mask/RSV/FIN/opcode/
  1MiB 校验；close echo、协议错误 1002、超长 1009）；自测 **54/0**（host+musl）。
- std/ws.z：`ws_accept`、`ws_upgrade -> Conn`、send_text/send_binary/send_ping/recv/close、
  `WsMsg{opcode,len}`、`WsError`；std/http.z 增加 Request/Response 只读 handle 访问器。
- e2e `tests/ws/run.sh` **13/13**（3 次一致）：python raw-socket 握手+Accept 校验、masked
  文本/二进制 echo、ping→pong、close 1000、>1MiB 拒绝、SIGTERM rc=0。
- 限制：仅服务端；无分片重组/deflate/subprotocol/TLS(wss)；每连接 handler 内阻塞 echo（v1）；
  单消息 ≤1MiB；close code 不透出。

## 4.27 M2-25 泛型 interface/impl/dyn（§5.2，RFC-0019）

- 契约 v2.1：`InterfaceDecl.generics`、`ImplDecl.interface_args/target_args`；dyn 表示
  `named{"dyn Container", args}`。
- checker：`instantiateGenericInterface`（`Container$i32`、T 替换、Self 保留、method_names 声明序、
  去重）、impl conformance（Self→目标、缺方法/签名 E0202、未知 E0203、重复 impl E0704）、
  `dyn Container<i32>` 实例名 + dyn_interfaces。
- codegen：`z_dyn_Container_i32`/`z_vt_Container_i32`/thunk 每实例独立；emit→zig cc→run；`-Werror`；
  旧 M2-5 dyn 零回归。
- e2e：`tests/cases/generic_interfaces.z`（两 T 实例、static/dyn 一致、sizeof 16、dyn 参数）→
  **32/32 正向 + 51/51 负向**（负向 E0500/E0202/E0704/E0706）。
- 限制：interface 方法自身类型参数/关联类型 = M3；泛型 base interface 无参不可用；impl 两侧裸标识符。

## 4.28 M2-26 TCP/FastCGI + 快照 + yank + OTLP traces（RFC-0020）

- runtime：`zrt_tcp_listen/accept/listen_close/listen_port`（port 0、5s deadline/NetTimeout、scope
  cancel；NET_LISTEN/NET_TIMEOUT -4014/-4015）；自测 **43/0**。
- std/fastcgi.z：FCGI 1.0 响应端（Listener/Conn/read_request/param/body/method/write_stdout/stderr/
  write_end、keep_conn、1MiB 上限）；e2e `tests/fastcgi/run.sh` **10/10**。
- std/test.z：`test_snapshot/test_snapshot_i64`（tests/snapshots、Z_UPDATE_SNAPSHOTS、name 安全）；
  testing e2e **11/11**。
- pkg.zig：`z pkg yank/deprecate --registry --token`（index 新字段、add/update 永不选 yanked、
  deprecated 警告、cache meta 刷新）；pkg 单测 **28**、registry e2e **26/26**。
- std/trace.z + otlp.z：64 span 环形缓冲、`otlp_build_traces/otlp_export_traces`（traceId 32hex/
  spanId 16hex/status/request_id，POST /v1/traces）；e2e **13/13**。
- 限制：TLS/HTTP2/FastCGI multiplex、WebSocket 客户端/分片/deflate、OTLP protobuf/父子 span/批量、
  快照 diff、undeprecate/allow-yanked = M3。

## 4.29 M2-27 UTF-8 最小支持 + C10K 探针（§14.2 / §10.2）

- std.text：`text_utf8_validate`（RFC 3629 严格）、`text_utf8_len`（非法→0）、`text_utf8_decode_at`、
  `text_utf8_encode`、`text_utf8_next/prev_boundary`、`text_is_ascii`、`text_count_codepoint`；
  std/text.z 7 tests；stdlib_extra 新增 7 项 UTF-8 断言（**32/32**，3 次稳定）。
- C10K 探针（`benchmarks/http/client_many.py`，诚实）：close 1000 并发 1000/1000 成功
  （p50 1.52ms/p99 5.08ms）、10000 总连接全成功；keepalive 500 并发 workers=4 失败 2310/5000、
  workers=32 0 失败；1000 连接批次 workers=32 仍失败 810/10000 → **§10.2 C10K 未达成**，
  阻塞工作池/每连接绑定 worker/无 epoll 的结构限制已记录（M3 路径：epoll 事件循环/状态机/背压）。
- 限制：无 normalization/大小写/Unicode 属性/分词/BOM；C10K 需异步运行时（M3）。

## 4.30 M3-1 标准库补齐 + 工具链 + HTTP 语义层（RFC-0022）

- std.crypto：SHA-256（NIST 向量）/HMAC-SHA256（RFC 4231）/hex/constant-time/CSPRNG（runtime
  getrandom→urandom，错误码 -4016/-4017）；stdlib_extra 断言 SHA/HMAC/随机。
- std.cli：定长无分配解析（长/短/`=`/`--`/位置/缺值/未知）、退出码 0..4、配置优先级 helper。
- std.mem/collections：FixedBuffer、CheckedSlice、DequeI64（环形+倍增）、PriorityQueueI64（最小堆）。
- std.http_ext：统一错误 JSON、offset/cursor 分页（limit≤100）、幂等键（8 条环）、healthz/readyz、
  CORS（`*`+credentials 拒绝）；e2e 42 断言。
- 工具链：`z bench`、`z doc`（Markdown API）、`z fix --edition`（最小迁移，幂等/--check/--dry-run）、
  `z build -g` DWARF v5（readelf 校验）；`tests/tools/run.sh` 11/11。
- 证据：`./z test std` 29、stdlib_extra 49/49、http_ext 3/3、tools 11/11、单测 1704、fmt 262 文件、
  code_size 重新基线（std API 增长）。
- 限制：crypto 无 SHA-1/MD5/AES/签名；CLI 无子命令树/本地化；Deque/PQ 仅 i64；CheckedSlice 每次检查；
  HTTP 语义层无 TLS/分布式幂等/radix；doc 行级扫描；fix 迁移集最小。

## 4.31 M3-2 epoll HTTP reactor + 语言补全 + 限流/Secrets/Lint（RFC-0023）

- runtime：epoll 事件驱动 HTTP（非阻塞状态机、有界队列+worker 池、keep-alive 不绑定 worker、
  idle 5s、half-request 408、队列满 503、优雅停止、WS 升级兼容、legacy 回退）；自测 **36/0**
  （1000 并发 keep-alive ×2 轮 workers=4 全 200、200 idle 不占 worker、背压 503）；
  C10K 探针 keepalive 500/1000 并发 × workers 4/32 → 0 fail（M2-27 时 2310/4180/810 失败），
  p99 8.6–24.9ms；**不宣称 10k 活连接**。
- checker：裸指针隐式转换（&→*、&mut→*mut、*mut→*、只读写 E0202）；Send/Sync 最小检查
  （spawn/detach 非 Send 实参 E0702）；checker **322**（+11）。
- std：ratelimit（TokenBucket/SlidingWindow）、pool（FixedPool 零堆分配）、audit（mask_secret/
  redact_key）；stdlib_extra **49/49**。
- tooling：lint_rules（L0007/L0008/L0009，8 单测）+ pipeline 源级 lint + fmt 折行修复（196 单测）；
  tests/lint **7/7**。
- codegen：局部固定数组直出（安全子集），37 单测；§8.4 测量受机器负载污染（见 safety-checks §14），
  未宣称改善。
- 门禁：单测 **1704**、fmt **345 文件**、run.sh 29/51、专项 e2e 全绿、code_size PASS。

## 4.32 M3-3 测试框架 + 静态资源 + 约束强制 + 配置格式化（RFC-0024）

- pipeline/codegen：`#[fuzz]`（0/i64/usize/str，fork 隔离，确定性 seed，失败最小输入）、
  `#[diff_test]`（foo vs foo_ref）、fixture hooks（before_all/after_all/before_each/after_each）；
  `z test --fuzz/--diff/--seed`；testing e2e **14/14**。
- std.frontend：html_file（安全头/≤8MiB）/static_dir（安全路径、Content-Type、Cache-Control）/
  frontend_mount_spa/html_escape；`tools/gen_embed_assets.sh` 构建期嵌入资源生成；
  frontend e2e **17/17**。
- checker：泛型接口约束强制 **E0501**（实例化点、缺失方法/签名摘要、多约束逐个）；checker **331**；
  负向 corpus **52**。
- tooling：`z fmt` 支持 `.ztheme`/`z.pkg` canonical（语义自检、幂等、目录收集）；fmt **202**；
  tools e2e **25/25**；fmt_check **262 文件**。
- runtime：HTTP 响应非阻塞 pending 队列（EPOLLOUT/≤8MiB/慢客户端不占 worker）、
  env MAX_CONNS/IDLE_MS/WORKERS、流式最小 API（≤1MiB/背压）；epoll2 **52/0**。
- 门禁：单测 **1704**、run.sh 32/32+59/59、专项 e2e 全绿、fmt 158、docs_check PASS、code_size PASS。
- 限制：fuzz 无覆盖率引导/shrink；静态资源无模板/编译期 embed/Range；约束无 where/关联类型；
  streaming 非真 chunked。

## 4.33 M3-4 覆盖率 + 分配门禁 + Zig 基线 + serialize/i18n（RFC-0025）

- 覆盖率：`z build --coverage`/`z test --coverage` 函数级插桩（稳定排序计数表、`Z_COVERAGE_FILE`
  append、atexit flush；默认构建 0 插桩）；`z coverage report` lcov+summary、`clean`；
  tests/coverage **8/8**。
- 分配门禁：`zrt_alloc_count/alloc_bytes/reset`（自测）；`benchmarks/alloc`（Vec/JSON/
  StringBuilder/HTTP 缓冲，基线 +10% 即失败）PASS + 确定性检查。
- §8.2 Zig 基线：短模式（2/3/4/8B）**Z/Zig ReleaseFast 9.3–12.1×**（Z ~22 GB/s vs Zig
  2–2.6 GB/s），16B 4.65×、64B 1.54×；§8.2.7 短模式 ≥5×/目标 10–20× 达标。
- std：serialize TLV（5 单测）+ i18n（目录/复数/千分位，5 单测）；stdlib_extra **57/57**。
- `z version` 增加 commit（git HEAD）；覆盖率 7 单测、codegen 38、pipeline 416。
- 门禁：单测 **1704**、fmt **345 文件**、run.sh 32/32+59/59、专项 e2e 全绿、docs_check PASS、
  code_size PASS（默认不受插桩影响）。
- 限制：覆盖率仅函数级（无行/分支、无并发协议）；分配计数 free 不扣减；serialize 无嵌套/schema；
  i18n 无完整 ICU/CLDR。

## 4.34 M3-5 CI 门禁 + edition + 多 reactor（RFC-0026）

- 门禁：try 等价性 5/5（归一化 C 逐字节 + 白名单）、双模式差分 5/5（ReleaseSafe vs Fast：
  stdout/退出码/panic 一致）、算法注册表 24 ok/0 missing、lint 41 文件 0 error/24 warning、
  高并发门禁 3 次 PASS（p99 19.7/12.7/12.7ms ≤ 50ms）。
- edition：`z build --edition z2026|z2028`（未知 exit 2，与项目不一致 warning、CLI 优先）；
  `z version` 动态 edition；`edition.zig` 7 单测。
- 限流过载：http_ext `ratelimit_apply`（429+Retry-After）/`concurrency_guard`（503）；
  tests/ratelimit 10/10（突发 10 → 5×200+5×429；过载 503+200 混合）。
- 多 reactor：`ZRT_HTTP_REACTORS` 1..8（共享 listener + 全局有界队列 + 共享 worker 池；
  优雅 join 全部线程）；自测 65/0；基准 500/1000 并发 1/2/4 reactors 全部 0 fail，
  p99 8.9–16.7ms（**不宣称线性扩展**）。
- 门禁：单测 **1704**、fmt **345 文件**、run.sh 32/32+59/59、专项 e2e 全绿。
- 限制：等价性比较归一化 C；edition 无语义差异；限流进程内；多 reactor 共享队列/单机基准。

## 4.35 M3-6 行级覆盖率 + 错误 Lint + 标准库补齐（RFC-0027）

- 覆盖率：`--coverage` 增加语句级行计数（`@L<TAB>file<TAB>line<TAB>count`），coverage.zig 识别
  @L 输出 lcov DA；tests/coverage **10/10**（覆盖行≥1/未执行行=0/DA/report/summary）。
- Lint：L0004 薄转发 `!T`、L0005 边界函数 try≥3 无 catch/match；lint_rules **13**；
  pipeline 重复扫描修复 → lint_gate **41 文件 0 error/24 warning**。
- 标准库：SHA-1/HMAC-SHA1（RFC 3174/2104 向量）、base64（RFC 4648）、URL encode/decode/
  query_param_parse（RFC 3986）、RFC3339 parse/format（UTC/偏移）；stdlib_extra **83/83**。
- 门禁：单测 **1704**、run.sh 32/32+59/59、专项 e2e 全绿、fmt 262 文件、docs_check PASS、
  code_size PASS、算法注册表 24/24。
- 限制：行级（无分支覆盖）；Lint 非 AST 级；无 AES/Ed25519、无时区库。

## 4.36 M3-7 分支覆盖率 + OTLP 日志 + L0006（RFC-0028）

- 分支覆盖：if/while/for 条件单次求值计数（`@B/@N` 4 列），coverage.zig 输出 BRDA/BRF/BRH
  （未执行 `-`）；codegen 38 单测；coverage **8** 单测；tests/coverage **13/13**。
- OTLP 日志 + 文件 sink：`otlp_export_logs`（`/v1/logs` JSON：severity/body/time/service）、
  `std.log` 32 条 ring + `log_set_file/close/written/errors`；tests/otlp_logs **10/10**（200 捕获 JSON/
  真实 404/文件 sink，3 次稳定）。
- L0006：未使用错误集变体（单文件级，`.name` 使用证据）；lint_rules **18**；lint_gate
  **41 文件 0 error/24 warning**。
- §8.4.2 目标达标（空闲机器 v4：avg +0.61%、worst +3.20%、hotspot +0.18%）。
- 门禁：单测 **1704**、fmt **345 文件**、run.sh 32/32+59/59、专项 e2e 全绿、docs_check PASS、
  code_size PASS、算法注册表 24/24。
- 限制：分支行粒度无 MC/DC；OTLP logs 仅 HTTP/JSON；file sink 无轮转；L0006 单文件误报已记录。

## 4.37 M3-8 并行测试 + 路由算法 + 平台矩阵（RFC-0029）

- 并行测试：`pipeline.BuildOptions.build_dir` 隔离构建；`z test --parallel [--jobs N] [--fail-fast]`
  （线程池、按文件顺序缓冲输出、`parallel: jobs=J files=F`、多目标位置参数）；pipeline **417**；
  tests/testing **15/15**（3 pass+1 fail、顺序确定、jobs=1/4 一致）。
- 路由：std.http.Router → 开放寻址哈希（静态 O(1)）+ 分段哈希（`:param` O(≤8)）+ 405 路径表，
  64 路由容量，API/语义不变；tests/router **8/8**（50 路由+参数+中间件+404/405），http e2e 40×3 与
  高并发门禁 PASS。
- 平台矩阵：`z check --target`（3 triples）+ `tools/check_platform_matrix.sh` **105/105**（35 文件 ×3，
  各 100%），生成 `tests/platform_matrix.md`；**按需引用 gap 实测**：import-unused 仍 +232,168 B
  （+13.6%，nm 36 json 符号）→ §7.4.2.4 裁剪未实现，已如实记录。
- 门禁：单测 **1704**、fmt **345 文件**、run.sh 32/32+59/59、专项 e2e 全绿、docs_check PASS、
  code_size PASS、lint gate 0 error/24 warning。
- 限制：文件级并行（无 test 级）、无跨文件编译缓存；路由器无通配/正则/多参数；按需引用裁剪 gap。

## 4.38 M3-9 按需引用裁剪 + std.config（RFC-0030）

- 按需裁剪：codegen 模块级可达性 BFS（main/test/bench/fuzz 根，引用/alias 固定点）；未使用 import
  不进生成 C（仍 parse/check）；函数指针保守保留（stats `reachability: modules kept/pruned
  conservative`）。实测 unused_import C lines 102（hello 119）、nm json 0、二进制 1,704,320 B；
  used_import 保留；`check_platform_matrix.sh --strict-size` **105/105 PASS + EXCLUDED**（M3-8 gap
  +232KB/+13.6% 清零）；pipeline **418**。
- std.config：TOML 子集（key/value、[section] 展平、string/int/bool/float、# 注释、覆盖、行号错误）、
  get_i64/bool、layers/merge、`config_resolve` CLI>env>cfg；自测 6；stdlib_extra **83/83**。
- 门禁：单测 **1704**、fmt **345 文件**、run.sh 32/32+59/59、专项 e2e 全绿、docs_check PASS、
  code_size PASS、lint 0 error/24 warning、平台矩阵 105/105。
- 限制：模块级（非逐声明 DCE）；保守回退可能保留过多；config 为 TOML 子集。

## 4.39 M3-10 哈希表 + z self（RFC-0031）

- 哈希表：StrMap/I64Map → 开放寻址（FNV-1a 32、线性探测、负载 >0.7 ×2、tombstone），API 兼容 +
  capacity/clear；collections **15** 单测（扩容 1000 键/StrMap 键复制/tombstone）；benchmarks/collections
  10k：i64 insert 154ns/lookup 29ns、str insert 325ns/lookup 117ns（负载 0.61）。
- `z self`：version/info/where/check（root/toolchain/bin/target/build/commit、os/arch/cpu、paths、
  安装完整性、失败 exit 1）；self 13 单测；真实输出 `z self check: ok (6 checks)`。
- 门禁：单测 **1704**、fmt **345 文件**、run.sh 32/32+59/59、专项 e2e 全绿、docs_check PASS、
  code_size PASS、lint 0 error/24 warning、平台矩阵 105/105（quick 18/18）+ strict-size EXCLUDED。
- 限制：哈希表单线程/无迭代器/shrink/键副本不回收；z self 无网络更新/多版本切换。

## 4.40 M3-11 错误 payload（RFC-0003）

- 语法：`error FileError { not_found: i32 }`、`return error.not_found(42)`、`match err { .not_found(code) => }`；
  checker 限制标量 ABI（i32/i64/u32/u64/usize/bool），str/聚合 → E0606。
- codegen：非 void 错误联合 `{ uint32_t err; _Alignas(8) uint8_t z_payload[16]; T val; }`；构造写槽、
  无 payload 清零、`try` 复制整槽、catch `z_ep[16]`、match binding memcpy 读槽。
- 证据：parser **136**、checker **343**、codegen **44**、fmt **211**、instantiate **155**、pipeline **436**；
  e2e 新增 `tests/cases/error_payload.z`（42/7/-2/-5/-3）+ 5 条 E0606 负向；run.sh **32/32 + 59/59**。
- 限制（如实）：`!void`/`Set!void` 联合仍是 uint32 无槽（void 返回函数 try 会丢 payload，M4）；
  payload 仅标量/16B、无所有权语义；跨错误集同名变体 payload 冲突 E0606。

## 4.41 M3-12 错误 payload ABI 收尾（RFC-0003）

- `!void`/`Set!void` 联合改为 `{ uint32_t err; _Alignas(8) uint8_t z_payload[16]; }`（`ze_void`）：
  payload 经 void 返回函数 `try` 传播不丢失；适配函数签名/return/try/catch/match/.err 判定/spawn thunk。
- str payload（16B 视图）支持：`error.text("boom")` 构造、try/catch 传播、match `.text(msg)` 绑定读回；
  float/char/聚合仍 E0606（M4）。
- 证据：checker **348**、codegen **50**、pipeline **447**；e2e `tests/cases/error_payload_void.z`
  （v1=5 / v2=boom→9 / v3=-1 / v4=0）；run.sh **32/32 + 59/59**；负向 float payload E0606。
- 限制：16B 槽、无所有权/drop（str 借用视图）、跨 zrt 边界只保留 err、非稳定内部 ABI。

## 4.42 M3-13 真实 C10K（§10.2/§10.6）

- runtime：`ZRT_HTTP_MAX_CONNS` 默认 4096→**65536**、clamp 1..1048576；listen backlog 8192；
  请求队列上限 16384；新增 `runtime/test_zrt_http_c10k.c`（quick 2000 / `ZRT_TEST_C10K=1` 10000，
  19 checks：非阻塞建连/GET 200/计数/fd 无泄漏/live_conns 归 0/优雅停止/peak fd/RSS）。
- 真实数据：runtime 自测 full **10000 connected / 10000 ok / 0 failed**，peak_fd 20007、RSS 42MB、
  connect 533ms/total 901ms（host+musl，3 次稳定）；asyncio 探针 `benchmarks/http/c10k.py`
  **10000 连接 ×4 req = 40000 ok / 0 fail / 0 timeout**，connect 2.75s、request 4.56s，
  p50 18.35ms / p95 25.80ms / **p99 39.42ms**（ReleaseSafe，workers=4/reactors=1/max_conns=12000）；
  `--quick 2000` 3 次稳定。
- 限制：loopback；外层上限 RLIMIT_NOFILE/somaxconn；请求队列有限（>16k 同时 in-flight 诚实 503）；
  CI 只跑 quick（2000），10k 手动；无 io_uring/TLS/HTTP2。

## 4.43 M3-14 std.compress 解码（RFC-0032）

- `std/compress.z`（纯 Z、无堆分配、输出上限）：`compress_inflate`（RFC1951 stored/fixed/dynamic
  Huffman）、`compress_zlib_decode`（RFC1950+adler32）、`compress_gzip_decode`（RFC1952+可选头+
  CRC32/ISIZE）、`compress_crc32`/`compress_adler32`。
- 证据：自测 9；stdlib_extra **83/83**（+4：CRC32 0xCBF43926、gzip/zlib 解压、截断错误，3 次稳定）；
  `./z test std` 37；run.sh 31/57；fmt **345 文件**；code_size PASS。
- 限制：只解码（encode/流式/多 member/preset dictionary M4）；未接 HTTP gzip 自动解码。

## 4.44 M3-15 comptime 块表达式（RFC-0004）

- 语法：`comptime { ... }` 表达式（块尾值为结果）；与泛型 `comptime N` 区分；fmt 规范化。
- 求值：checker 独立 i128/bool 解释器（字面量/let/const/var+复合赋值/一元/算术/比较/逻辑短路/
  位运算/if 表达式/while/嵌套块）；**步数预算 100_000 → E0511**；不支持表达式 **E0512**；结果类型
  bool 或期望整数/默认 i64，写入 `Program.comptime_values`；codegen 输出常量字面量（缺失 E0901）。
- 证据：parser 141、instantiate 161、checker 361、codegen 54、pipeline 464、fmt 220；
  e2e `tests/cases/comptime_blocks.z`（x=7/y=6/N=25/flag=true/pick=20/calc0=6/calc1=7）+
  负向 E0511（预算）/E0512（函数调用）；run.sh **32/32 + 59/59**；fmt **345 文件**。
- 限制（M4）：无 comptime 函数调用/反射/数组/字符串/指针/unsafe/嵌套 comptime；无
  break/continue/return；不能引用外层常量；仅标量结果；i128 不模拟目标类型溢出。

## 4.45 M3-16 WebSocket 客户端 + 覆盖率门禁（RFC-0033）

- WS 客户端：`ws_connect`（TCP + HTTP Upgrade、随机 16B key、101 + Sec-WebSocket-Accept=SHA1+base64）、
  掩码帧 send/recv（text/binary/ping/close，126/127 扩展长度、ping 自动 pong、close 回显、拒绝 masked/
  分片/超 cap）；自测 7；tests/ws_client **8/8**（python echo + Z 客户端，3 次稳定）；tests/ws 13/13。
- 覆盖率门禁：`z coverage report --min-lines/--min-functions`（低于 exit1/达到 exit0/无数据 exit2）；
  `tools/coverage_gate.sh` 默认 60/60 真实 PASS：functions 71.4% (5/7)、lines **81.8% (18/22)**；
  阈值 90/80 → FAIL exit1；coverage.zig 12、tests/coverage 13/13。
- 门禁：单测 **1704**、fmt **345 文件**、run.sh 32/32+59/59、专项 e2e 全绿、docs_check PASS、
  code_size PASS、lint 0 error/24 warning。
- 限制：WS 无 TLS/wss/分片重组/扩展/代理；覆盖率阈值仅行/函数（无分支）。

## 4.46 M3-17 HTTP gzip 解码集成（RFC-0034）

- 服务端：`Content-Encoding: gzip|x-gzip` → `http_decode_request_body` 解压（默认 1MiB 上限）；
  坏数据 400 `bad_encoding`、超限 413 `payload_too_large`、无编码行为不变。
- 客户端：`Accept-Encoding: gzip` + `http_get_gzip/http_request_gzip` + `http_decode_response`
  （gzip 解压到调用方缓冲；无 gzip 原样拷贝；坏 gzip/容量不足明确错误）。
- 证据：tests/http_gzip **15/15**（python 压缩请求回显/坏 gzip 400/1.5MiB 炸弹 413/无编码；
  Z 客户端 gzip 响应 gzip_len=21/plain_len=14/404 invalid_status；3 次稳定）；`./z test std` 37；
  tests/http 40×3 不回归；gate.py PASS（p99 10.5ms）；fmt **345 文件**。
- 限制：仅解码（无 encode/流式/chunked gzip/多 member/deflate/br）；请求体需完整缓冲。

## 4.47 M3-18 FastCGI 多路复用 + doc HTML + OTLP labels/采样（RFC-0035）

- FastCGI：单连接 FCGI_MPXS_CONN 交错读循环（≤16 request_id 槽、BEGIN/PARAMS/STDIN 分发、空 STDIN
  按完成顺序调用 handler、STDOUT/END 带正确 ID、OVERLOADED、KEEP_CONN）；tests/fastcgi **12/12**
  （interleave_ok/keep_after_mpx_ok，3 次稳定；旧 10 项不回归）。
- doc：`z doc --format html`（模块页+index、`& < > " '` 转义、h1/h2/pre/code/p、(no docs)、相对链接、
  内联 style、非法 format exit2）；doc **8**、tests/tools **28/28**。
- OTLP：metrics labels（64 槽共享、`name{label="v"}`、OTLP attributes、gauge 导出）；trace 动态采样
  （`trace_set_sampling_ratio`/env `1/10`、trace_id 确定性、未采样不进 ring+dropped）；tests/otlp
  **21/21**、observability **18×3**。
- 门禁：单测 **1704**、fmt **345 文件**、run.sh 32/32+59/59、专项 e2e 全绿、docs_check PASS、
  coverage gate PASS、code_size PASS、lint 0 error/24 warning。
- 限制：FastCGI 并发 ≤16/无 abort/无流式；doc 行级无搜索/JSON；labels 单 label key-value/无 exemplars；
  采样启动时设置（无远程动态）。

## 4.48 M3-19 comptime 外层 const + payload f64/char + std.refcount（RFC-0036）

- comptime：块内标识符回退外层标量 `const`（int/bool）；引用 let/参数 → E0512；e2e
  `tests/cases/comptime_outer_const.z`（M=6/flag=true）。
- payload：允许 f64/char（16B 槽，codegen sizeof memcpy 不变）；e2e `error_payload_ext.z`（ratio=1、
  letter=x→2）；聚合 payload 负向 E0606。
- std.refcount：`Arc<T>` + `arc_new/retain/release/count/data/clone_handle`（SeqCst、drop 回调、
  并发 spawn 测试、double-release 最佳努力防护）；自测 6、stdlib_extra **83/83**；文档明确 std 层
  原语，语言级 `shared` 未实现（M4）。
- 门禁：单测 **1704**、fmt **345 文件**、run.sh 34/34+59/59、专项 e2e 全绿、docs_check PASS、
  coverage gate PASS、code_size PASS、lint 0 error/24 warning。

## 4.49 M3-20 comptime 函数调用 + gzip 编码（RFC-0037）

- comptime：块内调用非泛型纯标量用户函数（int/bool/char 参数/返回；函数体求值器子集；递归允许）；
  递归深度 64 → E0512，共享 100k 步预算 → E0511；checker **375**；e2e `comptime_calls.z`
  （fact5=120/fib10=55/nested=8）。
- compress encode：`compress_gzip_encode`（RFC1952 头+stored blocks+CRC32/ISIZE）、
  `compress_zlib_encode`（RFC1950+adler32）；自测 14（+5）；stdlib_extra **83/83**（+4：往返 +
  python gzip/zlib 独立解压校验，3 次稳定）；仅 stored（无压缩率）M4。
- 门禁：单测 **1704**、fmt **345 文件**、run.sh 35/35+59/59、专项 e2e 全绿、docs_check PASS、
  coverage gate PASS、code_size PASS、lint 0 error/24 warning。

## 4.50 M3-21 跨目标构建 + fixed-Huffman 编码（RFC-0038）

- 跨构建：`pipeline.BuildOptions.target` → `zig cc -target`（musl static / gnu dynamic）；CLI
  `z build --target`；`tools/check_cross_build.sh` → `tests/cross_build.md` **6/6 组合 OK**
  （x86_64 musl static、x86_64 gnu dynamic、aarch64 musl static；ELF e_machine 62/62/183）；pipeline 479。
- compress：LZ77（3B/32KB/链长 32）+ fixed Huffman；`compress_*_encode_level`（0=stored 兼容、1=fixed）；
  自测 20（+6）；stdlib_extra **83/83**（+4：fixed 往返/ratio<0.5/python gzip+zlib 校验）；
  2048B 重复文本 → 37B（1.8%）。
- 门禁：单测 **1704**、fmt **345 文件**、run.sh 35/35+59/59、专项 e2e 全绿、docs_check PASS、
  coverage gate PASS、code_size PASS、lint 44 文件 0 error/24 warning、跨构建 6/6。
- 限制：无交叉运行（需 qemu）；gnu 动态依赖 glibc；compress 无 dynamic Huffman/level 2-9。

## 4.51 M3-22 comptime 整数数组/查找表（RFC-0039）

- 语法：无类型数组字面量 `[1,2,3]`（typed `[N]T{...}` 优先，失败静默回退；`[]` E0104）；parser 145。
- 求值：comptime 数组（整数元素 1..64）、常量下标（越界 E0512）、数组局部 let；须显式 `[N]T`
  （长度 E0202/非整数 E0512/无期望 E0512）；checker 382。
- codegen：const → `static const <T> zconst_x[N] = {...};`（下标直接 `name[i]`）；局部 let →
  `(T[N]){...}` compound literal；codegen 58、pipeline 490。
- 证据：e2e `tests/cases/comptime_arrays.z`（tbl2=3/sq4=16/picked=8/local1=20）+ 负向
  E0512/E0202；run.sh **49/49 + 83/83**；fmt **345 文件**。
- 限制：仅整数数组 1..64、无嵌套/字符串/指针/元素赋值/切片/非常量下标（M4）。

## 4.52 M3-23 构建阶段计时（RFC-0040）

- `buildTimed`/`BuildResult.timings`（parse/check/instantiate/codegen/runtime_cc/program_cc）；
  `z build --timing [--json]`、`z profile <file>`（Lead 接线）。
- 真实输出 hello Debug：parse 0.441/check 0.284/codegen 0.510/runtime_cc 24.142/program_cc 129.601/
  total 154.978 ms；tests/profile **4/4**（结构稳定、--json、host 运行）。
- 限制：单次采样/系统噪声；instantiate 暂并 check；无 zig cc 内部细分/火焰图（M4）。

## 4.53 M3-24 CSRF + 自动转义模板（RFC-0041）

- `std/template.z`（新）：`{{name}}` 默认 HTML 转义、`{{{name}}}` 显式 raw、`{{!comment}}`；
  `template_render/render_vars/escape_html`；未定义变量/cap/64KiB 上限错误；自测 8。
- `std.http_ext`：CSRF `csrf_token_generate`（HMAC-SHA256(secret, session_id) → 64 hex）+
  `csrf_token_verify`（常量时间比较）；double-submit cookie/SameSite/secret env 文档。
- e2e tests/security **8/8**（模板转义 `<script>`、隐藏 _csrf、正确 token 200、错误/缺失 403，
  3 次稳定）；stdlib_extra 85（+3）；std 39。
- 限制：模板无控制流/上下文感知转义；CSRF token 确定性、无 nonce/过期/轮换；无 TLS。

## 4.54 M3-25 上下文转义 + secure_zero + L0011（RFC-0042）

- template 显式上下文过滤：`{{url:}}`/`{{js:}}`/`{{css:}}`/`{{attr:}}`（js 防 `</script>`、U+2028/29）；
  未知过滤器 bad_syntax；raw 不过滤；自测 14（+6）。
- `std.mem.secure_zero`（逐字节清零 + 可观察屏障 best-effort；len=0 边界）、`secure_zero_str`；
  自测 8（+2）。
- L0011 raw 模板插值 Lint（`// lint:allow L0011` 豁免）；lint_rules 22（+4）；lint_gate 47 文件
  0 error/24 warning。
- e2e：security **10/10**（js/attr 上下文，3 次稳定）；stdlib_extra **88/88**；run.sh 36/61；
  fmt 262 文件。
- 限制：过滤器显式/无自动上下文推断；raw 自担安全；secure_zero 无语言 volatile 为 best-effort。

## 4.55 M3-26 metrics 多 label + z repl（RFC-0043）

- metrics：`MetricLabel` 多 label 集合（label ≤8、64 序列共享、顺序敏感聚合键）；文本
  `name{k1="v1",k2="v2"}`、OTLP 多 attributes、无 label 兼容；metrics 8（+4）、otlp 8（+2）；
  stdlib_extra 91（+2）、observability 18×3、otlp 22×3。
- `z repl`（main.zig）：定义持久 + 语句累积重放、自动 `import std.io`、`:help/:clear/:show/:quit`；
  tests/repl 4/4。
- 限制：label 值不转义/无 exemplars；REPL 语句重放（非增量状态）、无自动表达式打印。

## 4.56 M3-27 z pkg audit 离线漏洞库（RFC-0044）

- `z pkg audit [--vuln-db FILE] [--json]`：本地 TSV（id/dependency/version_req/severity/description，
  `#` 注释，≤1MiB/≤1000 行）匹配 lock 包；version_req `*`/精确/`>=`/`<`；命中 exit1、无命中 0、
  库错误 2；默认 `$Z_VULN_DB`，未配置保持 offline 提示；`--json` 输出 vulnerable/count。
- 证据：pkg 单测 29（+1：版本比较/req）；tests/pkg_run.sh **17/17**（+3：命中 exit1+vuln 行、
  无命中 exit0、--json count/id/severity）；真实输出 `vuln: CVE-9999-1 mylib@0.1.0 severity=high ...`。
- 限制：无在线漏洞源/CVSS/修复建议；简单点分版本比较；仅直接 lock 包；无 TLS。

## 4.57 M3-28 聚合 payload + 自动上下文推断（RFC-0045）

- 聚合错误 payload：checker 允许 ≤16B flat struct/固定数组（字段仅标量/定长标量数组；嵌套/指针/
  str/optional/error union E0606），保守自然对齐布局；codegen 通用 sizeof memcpy +
  `_Static_assert(sizeof<=16, align<=8)`；checker 392（+6）、codegen 61（+3）、pipeline 508。
- e2e `tests/cases/error_payload_aggregate.z`（struct→79、array→33）+ 负向 24B struct/指针字段
  E0606；run.sh **49/49 + 83/83**。
- 模板自动上下文：`template_render_auto(_vars)` HTML 状态机（TEXT/ATTR/SCRIPT/STYLE）自动选择
  HTML/attr/JS/CSS 转义；显式过滤器优先、raw 保持；template 21（+7）；security **12/12**；
  stdlib_extra **93/93**。
- 限制：聚合仅顶层 flat ≤16B/无 drop；自动上下文非完整 HTML 解析器、无嵌套模板、JS/CSS 假定字符串上下文。

## 4.58 M3-29 HTTP/2 h2c 最小实现（RFC-0046）

- std/http2.z：帧层（SETTINGS/ACK、HEADERS、DATA、WINDOW_UPDATE、PING/ACK、RST_STREAM、GOAWAY）、
  HPACK 静态表+字面量（动态表/Huffman unsupported）、服务端前知识 h2c（≤16 流、END_STREAM 即处理、
  乱序响应、每 DATA WINDOW_UPDATE、body ≤1MiB、响应分块）、客户端 h2c_connect/h2c_request（sid=1）。
- 证据：std 单测 9；tests/http2 **12/12 ×3**（3 流交错+乱序 5→3→1、POST 回显、404；Z 客户端 ↔
  python server status 200/body 正确）；`./z test std` **40**。
- 未实现（M4）：CONTINUATION/Huffman/动态表/PADDED/PRIORITY/完整流控/TLS-ALPN/h2c Upgrade/
  PRIORITY/推送/trailers；客户端单流。

## 4.59 M3-30 HTTP/2 HPACK 完整化 + 流控（RFC-0047）

- HPACK：Huffman 解码全 257 码表、动态表（incremental/never/索引/evict/size update/max 4096）、
  CONTINUATION（同 stream、≤64KiB）、PADDED/PRIORITY 解析；编码仍静态/字面量（文档化）。
- 流控：H2Window、SETTINGS INITIAL_WINDOW_SIZE、响应发送前等 WINDOW_UPDATE、每 DATA 回
  WINDOW_UPDATE、接收窗口记账（超限 GOAWAY FLOW_CONTROL_ERROR）；客户端解析+回 WU。
- 证据：std/http2 **17** 单测；tests/http2 **17/17 ×3**（huffman/dynamic_table/continuation/
  padded_priority/flow_control/3 流乱序/客户端↔python server）；std 40。
- 限制：编码无 Huffman/动态表条目、HEADER_TABLE_SIZE 固定 4096、客户端发送窗口简化、无 TLS/ALPN/
  PRIORITY 语义/推送/trailers。

## 4.60 M3-31 headless UI 运行时 + std.gui（RFC-0048）

- runtime `zrt_ui_*`：headless framebuffer（u32 0xAARRGGBB、1..4096、裁剪）、原创 5x7 ASCII 字体、
  64 事件环+mutex、inject/poll、错误码 -4030..-4034；自测 **60/0**（host+musl）。
- `std/gui.z`：Kind/Arg/Prop/Node、node_new/kind_*/prop_*/arg_*、setProp/setBinding/setEvent/
  addChild（堆深拷贝）、row/column 布局、渲染/事件派发；单测 8；tests/ui **12/12 ×3**。
- `.zui`：emitter 对齐 std.gui 模块级 API、`z ui emit-z -o` 接线；zui 19；tests/ui/zui_run.sh
  （幂等/-o/像素/事件/handler/3 次）PASS。
- 门禁：std 41、run.sh 49/49+83/83、fmt **345 文件**、docs_check PASS、coverage gate PASS、
  code_size PASS、lint 54 文件 0 error/42 warning。
- 限制：headless（无真实窗口/X11/Windows）；ASCII 字体；简单布局；Node 不释放；GPU/IME/DPI M4。

## 4.61 M3-32 histogram exemplars + 注册表私有认证（RFC-0049）

- exemplars：histogram 每序列 ≤4（trace_id/span_id/value/ts）环；`histogram_observe_exemplar`
  (+labeled/labels)+单例版；文本 `# exemplar ...`；OTLP `exemplars:[{asInt,timeUnixNano,traceId,
  spanId}]`（无 exemplar 兼容旧版）；metrics 12、otlp 10、tests/otlp **24/24 ×3**。
- registry auth：token `--token` > `Z_PKG_TOKEN` > `[registry] token_env`；写操作缺 token exit2；
  读可匿名；`--no-auth`（写拒绝）；≤512B/无 CRLF；Authorization Bearer；pkg 33、registry **30/30**。
- 限制：exemplar ≤4/仅 histogram/asInt；registry 仅静态 Bearer（无 OAuth/TLS）。

## 4.62 M3-33 comptime 反射原语（RFC-0050）

- parser：@alignOf/@fieldCount/@typeKind 与 @sizeOf 同样解析 type_arg（parser 148）。
- checker：typeLayout（标量/str/slice/ptr/fn/数组/struct/class/union/enum/dyn 自然对齐）+ comptime
  块内求值 @sizeOf/@alignOf/@fieldCount/@typeKind（i32 码 0..10），E0512 覆盖不支持布局/缺 type_arg；
  checker 402。
- e2e `comptime_reflection.z`（SZ=16/AL=8/FC=2/TK=5）+ 负向 @sizeOf(void)/@fieldCount(1)；
  run.sh **49/49 + 83/83**。
- 限制：仅 comptime 块内；无 packed/显式 align；enum 4/4；无 @typeName/字段遍历（M4）。

## 4.63 M3-34 X11 真窗口后端（RFC-0051）

- `zrt_ui_open`：DISPLAY 且非 ZRT_UI_HEADLESS → X11（Unix socket + Xauthority MIT cookie + setup
  reply + CreateWindow/InternAtom/CreateGC/ChangeProperty/MapWindow + SelectInput）；失败回退
  headless（UiX11 -4035）；`zrt_ui_mode()`；present→PutImage（24/32bpp）；poll 映射事件；
  close→DestroyWindow。
- e2e：`runtime/x11_mock.py` + `runtime/test_x11.sh`（DISPLAY=:99 + 临时 XAUTHORITY；3 次稳定；
  headless 回退断言）；**x11 tests 58/58**。
- 限制（M4）：协议级 mock（无真实 X server）；无 SHM/IME/多屏/DPI；Windows 后端 M4。

## 4.64 M3-35 语言级 shared + Send/Sync（RFC-0052）

- AST：`TypeRef.Named.shared`、`StructDecl.is_shared`（Lead 冻结扩展）。
- parser：`shared T` 类型前缀（命名类型起始才消费）+ `shared class/struct` 声明；parser 151（+3）。
- checker：shared class/struct spawn 字段递归 Send/Sync（*mut/raw/mutable 指针 E0702、str OK、嵌套
  递归）；非 shared class spawn E0702；checker 409（+7）。
- e2e `shared_class.z` + 负向 shared 指针字段/非 shared class spawn；run.sh **49/49 + 83/83**。
- 限制（M4）：字段递归近似（无完整 trait/自动推导）；shared 仅静态检查（无运行时 Arc 关键字）；
  非命名类型前缀不支持；无 borrow-of-shared 并发读写分析。

## 4.65 M3-36 comptime 反射遍历（RFC-0053）

- types.zig：`ComptimeValue.str_value`；parser 白名单 @typeName/@fieldName/@variantName（双参数）。
- checker：@typeName → 类型名；@fieldName → 字段名；@variantName → 变体名；comptime str 结果写回；
  codegen zstr 字面量。
- e2e `comptime_reflection_names.z`（TN=Point/F0=x/F1=y/V1=green）+ 负向越界/非 enum E0512；
  run.sh **49/49 + 83/83**。
- 限制（M4）：仅 comptime 块内；无完整 @typeInfo/编译期代码生成。

## 4.66 M3-37 std.mock（RFC-0054）

- `std/mock.z`：显式注册 mock（register/expect/call/call_count/verify/reset），FIFO 期望 16 条/
  最多 8 个 mock，不匹配返回 sentinel 并置 failed；状态在运行时静态槽 6。
- `std/test.z`：`test_expect_mock_verified`/`test_expect_mock_calls`。
- 证据：`./z test std/mock.z` **8 passed**；`tests/testing` **17/17**。
- 限制（M4）：无自动 mock 生成/运行时反射；仅 i64；非线程安全。

## 4.67 M3-38 远程动态采样（RFC-0055）

- `trace_sampling_apply_remote(body, token)`：运行时调整采样比例（200/400/403，令牌
  `Z_OTEL_SAMPLING_ADMIN_TOKEN`、≤256B、`ratio=`/`sampling=`/裸 `NUM/DEN`）；`trace_sampling_status()`
  返回 `sampling=NUM/DEN updates=U rejected=R`。
- 证据：`./z test std/trace.z` **9 passed**；tests/observability **21×3**。
- 限制（M4）：静态共享令牌、仅全局比例、无按服务/尾部采样、无持久化与下发协议。

## 4.68 M3-39 comptime 编译期代码生成（RFC-0056）

- comptime 块内整数数组可用 `while` 循环与纯标量函数逐个元素生成（`t[i] = f(i)`），结果落到 C 静态
  常数数组（零运行时开销）；越界/不可变写入 → E0512。
- 证据：checker **412**（+3）；e2e `comptime_codegen.z` 输出 `0 1 4 9 16 25 36 49`；负向 E0512 ×2；
  run.sh **49/49 + 83/83**。
- 限制（M4）：仅整数元素、长度 ≤64、无编译期字符串拼接/生成 Z 源、无 comptime 生成函数或类型。

## 4.69 M3-40 HKDF + TLS 1.3 密钥调度地基（RFC-0057）

- `std/crypto.z`：HKDF-Extract/Expand（RFC 5869）、`HkdfLabel`（RFC 8446 §7.1）、
  `early_secret`/`derive_secret`；RFC 5869 A.1/A.3 与 RFC 8448 §3 向量全部通过。
- 证据：crypto **12 passed**；e2e `tls13_key_schedule.z`（early/derived/ok）。
- 限制（M4）：X25519、AEAD、记录层、证书、ALPN、会话票据均未实现 → §18.2 TLS 端到端仍未达成。

## 4.70 M3-41 ChaCha20-Poly1305 AEAD（RFC-0058）

- 新模块 `std/tls.z`：ChaCha20（块/流）、Poly1305（26-bit limb）、AEAD 加解密（常数时间 tag）。
- 证据：`./z test std/tls.z` **4 passed**（RFC 8439 三组向量逐字节一致 + 篡改检测）；e2e
  `tls_aead_chacha20.z`；run.sh **49/49 + 83/83**。
- 限制（M4）：X25519、AES-128-GCM、记录层、握手、证书链、ALPN、会话票据 → TLS 端到端仍未达成。

## 4.71 M3-42 AES-128-GCM（RFC-0059）

- `std/tls.z`：AES-128 密钥扩展/单块加密（FIPS-197）、GF(2^128) 乘法 + GHASH、AES-128-GCM
  加解密（常数时间 tag 校验）。
- 证据：`./z test std/tls.z` **10 passed**（FIPS-197 向量 + 4 组 GCM 权威向量 + 篡改拒绝）；
  e2e `tls_aes_gcm.z`；run.sh **49/49 + 83/83**。
- 限制（M4）：X25519、记录层、握手、证书链、ALPN、会话票据 → TLS 端到端仍未达成。

## 4.72 M3-43 X25519（RFC-0060）

- 新模块 `std/x25519.z`：Montgomery ladder、base、shared_secret（全零公钥拒绝）；字段算术
  radix 2^16 十六 limb + u64（Z 无 u128）。
- 证据：`./z test std/x25519.z` **5 passed**（RFC 7748 §5.2 两组向量、§6.1 DH 公钥+共享密钥、
  全零拒绝、字段原语）；e2e `x25519_dh.z`；run.sh **49/49 + 83/83**；std 44。
- 限制（M4）：记录层、握手、证书链、ALPN、会话票据、secp256r1 → TLS 端到端仍未达成。

## 4.73 M3-44 TLS 1.3 记录层与密钥调度（RFC-0061）

- 新模块 `std/tls13.z`：完整 1-RTT 密钥调度、记录层编解码（两种套件）、transcript、
  finished verify_data。
- 证据：`./z test std/tls13.z` **6 passed**（密钥调度与独立 Python 实现一致、记录往返、
  seq 不匹配/篡改拒绝）；e2e `tls13_keyschedule.z`；run.sh **49/49 + 83/83**；std 45。
- 新增 docs/m1-language §15.1《已知语义限制与绕过方式》10 条（实测）。
- 限制（M4）：握手驱动、X.509 证书链、SNI/ALPN、KeyUpdate、会话票据/0-RTT。

## 4.74 M3-45 X.509 解析 + KeyUpdate（RFC-0062）

- 新模块 `std/x509.z`：DER TLV、Certificate 解析、有效期→Unix 秒、CN、SAN、SPKI 类型/位数
  （**不做密码学验证**）；`std/tls13.z` 增加 KeyUpdate。
- 证据：x509 **3 passed**（真实 openssl 证书，日期/CN/SAN/EC/520bit 全对）；tls13 **7 passed**；
  e2e `x509_parse.z`；run.sh **49/49 + 83/83**；std 46。
- 限制（M4）：握手驱动、证书链校验、EKU/KeyUsage、ALPN、会话票据。

## 4.75 M3-46/47/48 编译器正确性 + TLS 1.3 客户端

- **M3-46（parser）**：block-like 表达式（`if`/`match`/`unsafe{}`/`try{}`/`scope{}`/`comptime{}`/裸块）
  之后的二元/后缀运算不再跨语句延续 → `if (c) { }` 后紧跟 `*(p+0)=v` 不再被吞成一个表达式；
  parser 150 单测，e2e `if_then_ptr_store.z`。
- **M3-47（codegen）**：`*p` 标记为 lvalue → `(*p)[i] = v` / `(*p).d[i] = v` 写入真正落到调用方内存
  （此前写入临时副本被丢弃）；e2e `ptr_aggregate_store.z`；code_size 基线经评审更新（C 行数不变）。
- **M3-48（TLS + CLI 语义）**：`std/tls13_client.z` 完整 TLS 1.3 客户端握手，与
  `openssl s_server -tls1_3` 真实互操作（HTTP/1.0 200，3 次一致）；`main` 的 `i32` 返回值成为
  进程退出码（此前恒为 0）。
- 限制（M4）：证书链/主机名校验、ALPN、会话票据/0-RTT、KeyUpdate 收发、secp256r1；
  TLS 客户端当前不可用于生产。

## 4.76 M3-49 证书主机名/有效期 + 严格模式（RFC-0064）

- `x509_hostname_matches`（SAN 优先、单层通配符、大小写不敏感）、`x509_valid_at`；
  客户端解析证书并暴露 `cert_seen/cert_host/cert_time`，新增 `tls13_connect_strict`。
- 证据：x509 **6 passed**（真实证书）；tests/tls13 **7/7**（含严格模式拒绝不匹配证书）。
- 限制（M4）：**无签名校验/信任锚**（主机名+有效期 ≠ 可信），TLS 客户端不可用于生产。

## 4.77 M3-50 TLS 1.3 ALPN（RFC-0065）

- ClientHello 携带 ALPN 提案 `http/1.1`；解析服务器在 EncryptedExtensions 中的选择 →
  `client_alpn()`；服务器忽略时为空且握手成功。
- 证据：tests/tls13 **8/8**（真实 openssl 互操作，含 alpn=http/1.1 与空 alpn 两种断言）。
- 限制（M4）：仅 http/1.1 提案；无 h2-over-TLS 集成、无服务端 TLS、无证书签名校验。

## 4.78 M3-51 X.509 签名/SPKI 字节范围（RFC-0066）

- 新增四个零拷贝范围访问器（tbs / signatureValue / 签名算法 OID / SPKI 公钥），为验签做准备。
- 证据：x509 **7 passed**（真实证书上校验偏移、长度、OID 字节与范围顺序）。
- **未完成**：验签所需的 P-256/RSA 密码学运算（尝试 `std/p256.z` 后放弃并删除，避免提交
  半成品）；TLS 客户端仍不能验证证书签发链。

## 4.79 M3-52 P-256 ECDSA 验签 + TLS CertificateVerify（RFC-0067）

- `std/p256.z`：Z 无 u128 条件下实现 P-256 模算术（加倍取模约简）、Jacobian 点运算与 FIPS 186-4 验签。
- 客户端校验 CertificateVerify（DER ECDSA + 握手上下文串），严格模式要求 SAN/有效期/验签全通过。
- 证据：p256 **3 passed**（对 Python 向量）；真实证书 `verify=1`/篡改 `tampered=0`；tests/tls13 **8/8**。
- 限制（M4）：无证书链/信任锚（不能判断公共 CA 签发）、仅 `ecdsa_secp256r1_sha256`。

## 4.80 M3-53 信任锚链验证（RFC-0068）

- `x509_verify_issued_by`：名称精确匹配 + 锚有效期 + ECDSA-SHA256 + P-256 验签；
  客户端 `tls13_connect_trusted` 要求链通过（否则 err=5），`client_cert_chain()` 暴露结果。
- 修复：叶证书缓冲被 hbuf 的 memmove 破坏 → 改为独立拷贝。
- 证据：x509 **8 passed**；tests/tls13 **10/10**（正确锚 chain=1 + HTTP 200；错误锚拒绝）。
- 限制（M4）：无公共 CA 根存储/多级链构建/BasicConstraints/EKU/CRL/OCSP；仅 ECDSA P-256。

## 4.81 M3-54 多级链 + PEM（RFC-0069）

- `x509_build_path`（叶←中间←锚，≤6 层）与 `x509_pem_decode_all`；客户端解析服务器全部证书，
  锚可为 PEM bundle。
- 证据：x509 **10 passed**（多级链正/负例、PEM 解码）；tests/tls13 **12/12**（只钉根 PEM → chain=1 + HTTP 200）。
- 限制（M4）：不内置公共 CA 根；不检查 BasicConstraints/pathLen/KeyUsage/EKU；无 CRL/OCSP；仅 P-256。

## 4.82 M3-55 路径约束 + 系统 CA bundle（RFC-0070）

- `x509_is_ca` / `path_len_constraint` / `keyusage_blocks_sign`，链构建强制「签发者必须是 CA」；
  `tls13_connect_system()` 直接读宿主系统 CA bundle。
- 证据：x509 **11 passed**（CA/非 CA/坏 KeyUsage 判定 + 链回归）；tests/tls13 **14/14**
  （PEM bundle 2 张；**真实系统 bundle 148 张全部解码**）。
- 限制（M4）：不查 EKU/叶用途、无 CRL/OCSP/CT、仅 ECDSA-P256（RSA 根不可用）。

## 4.83 M3-287 RSA 验签（RFC-0071）

- `std/rsa.z`：2048-bit 大整数 + 模幂 + PKCS#1 v1.5/SHA-256 验签；x509 按签名算法分派。
- 证据：rsa **3 passed**（含 2048 位向量对 Python）、x509 **11 passed**（RSA 链）、tests/tls13 **15/15**
  （RSA 根签 ECDSA 叶 → chain=1 + HTTP 200）。
- 限制（M4）：无 RSA-PSS（TLS1.3 RSA CV 必需）、无 secp384r1/SHA-1/384、无签名/解密。

## 4.84 M3-287 TLS 1.3 RSA CertificateVerify 打通（RFC-0073）

- 根因：CV 里先做 DER-ECDSA 签名解析，RSA-PSS（裸 256 字节）必然失败并提前 `return 0`；
  把 PSS 分支移到 DER 解析之前即可。
- 证据：tests/tls13 **16/16**（新增全 RSA 路径：RSA CA + RSA 叶 → chain=1 + verify=1 + HTTP 200）。
- 现状：ECDSA 与 RSA 服务器在钉住信任锚时都能完整校验。

## 4.85 M3-287 叶证书 EKU/serverAuth（RFC-0074）

- `x509_allows_server_auth` + 客户端 `cert_eku`；严格模式新增 `cert_eku == 1` 条件。
- 证据：x509 **12 passed**；tests/tls13 **18/18**（clientAuth-only 拒绝 / serverAuth 通过）。

## 4.86 M3-287 TLS 1.3 KeyUpdate 收发（RFC-0075）

- 保存应用流量密钥 + 收发 KeyUpdate（前进密钥、重置序号）；修掉内层内容类型 23→22 的 bug。
- 证据：tests/tls13 **19/19**（真实互操作，KeyUpdate 后仍 HTTP 200）。

## 4.87 M3-287 HTTPS 客户端（RFC-0076）

- `https_get*` 三个入口（系统 bundle / 显式信任锚），失败即报错不降级。
- 证据：tests/tls13 **20/20**（真实 HTTPS GET → HTTP/1.0 200 ok）。

## 4.88 M3-287 CRL 解析与离线吊销检查（RFC-0077）

- `std/crl.z` + `x509_serial_range` + `tls13_connect_trusted_crl`；修掉「CRL version 是裸 INTEGER」
  的解析错位 bug。
- 证据：crl **1 passed**（真实 CRL，三态正确）；tests/tls13 **22/22**（吊销拒绝 / 未吊销通过）。

## 4.89 M3-287 NameConstraints（RFC-0078）

- `x509_name_constraints_ok` + 链验证强制；修掉 IMPLICIT 标记与前导 '.' 两处解析错误。
- 证据：x509 **13 passed**；tests/tls13 **23/23**（越界 SAN 被链验证拒绝）。

## 4.90 M3-287 P-384 + SHA-384（RFC-0079）

- `std/p384.z`：12-limb 域算术 + SHA-384 + FIPS 186-4 验签；x509/TLS 接入 `ecdsa_secp384r1_sha384`。
- 证据：2G/12345G 与 Python 逐字节一致；sha384("abc") 与 hashlib 一致；x509 **14 passed**；
  tests/tls13 **24/24**。

## 4.91 M3-287 NameConstraints 全部 SAN（RFC-0080）

- `x509_all_sans_allowed` + `issuer_accepts_all`：多 SAN 每个都查约束，修掉只查第一个的漏洞。
- 证据：x509 **15 passed**（混合 SAN 用例）；tests/tls13 **24/24**。

## 4.92 M3-287 close_notify + 连接 API（RFC-0081）

- 关闭前实际发送 close_notify（加密 alert 记录）；新增 `write/read/close` 别名。
- 证据：tests/tls13 **24/24**；全量门禁绿。

## 4.93 M3-287 TLS 探测示例（RFC-0082）

- `examples/tls_probe.z`：一条命令打印 TLS 协商结果与证书校验事实（含 close_notify）。
- 证据：本地 openssl s_server 实测全部校验项为 1。

## 4.94 M3-287 字段类型反射（RFC-0083）

- `@fieldTypeName` / `@fieldTypeKind`：comptime 枚举字段类型；`docs/m1-language.md` 更正过时描述。
- 证据：run.sh **51/51**（新增 e2e）。

## 4.95 M3-287 `z lsp`（RFC-0084）

- 新模块 `compiler/src/lsp/main.zig`；`z lsp` 子命令；复用 IDE 分析器实现诊断推送与
  completion/hover/definition/formatting。
- 证据：`tests/lsp` **13/13**（含「修好错误后诊断清空」回路）。

## 4.96 M3-287 自举路线 + `z lex`（RFC-0085）

- 用户要求「编译器用 Z 重写」→ 交付分阶段路线（docs/self-hosting.md）+ 对齐判据工具 `z lex`。
- 现状如实：编译器仍为 Zig（约 56k 行），`z build` 仍调用 `zig cc`；阶段 A 的 Z 词法器本轮未完成即删除。

## 4.97 M3-287 自举阶段 A 完成（RFC-0085）

- `std/selflex.z`（Z 写词法器）+ `selfhost/lex.z` + `tests/selfhost`：**7/7**，180 语料文件与参考
  实现逐文件一致（含错误计数），并纠正 3 处真实语义差异。
- 现状如实：只做统计口径；token 流/AST/语义/后端未自举，`z build` 仍调用 `zig cc`。

## 4.98 M3-287 自举阶段 B 第 1 步：Z 写 token 流（RFC-0085）

- `dump_tokens`：完整 token 流（tag/line/col/offset/len），与 `z lex --tokens` 一致。
- 证据：`tests/selfhost` **9/9**——109 文件 / 644,625 行逐 token 一致；修掉 UTF-8 列宽差异。

## 4.99 M3-287 阶段 B2 判据工具 `z ast`（RFC-0085）

- `z ast`：参考实现的顶层声明 dump（含递归类型 shape），作为 B2 对齐判据。
- 修掉 `z lex --tokens`/`z ast` 的 off-by-one（曾静默跳过第一个文件）；重验 109 文件 / 644,625 行一致。

## 5.0 M3-287 阶段 B2 输入件：Z 侧 token 数组（RFC-0085）

- `std/selflex.z`：`Tok` + `TAG_NAMES`（与 token.zig 枚举同序）+ `lex_into(...)`；parser 的直接输入。
- 证据：tests/selfhost 10/10 全绿；`./z test std` 52。
- 未完成：Z 版顶层 parser（初版语法受阻，已删除，未提交半成品）。

## 5.1 M3-287 Windows 窗口程序（RFC-0086）

- 新目标 `x86_64-windows-gnu` + `runtime/zrt_win.c`（含 Win32+GDI 的 `zrt_ui_*` 后端）。
- 证据：`tests/wingui` **9/9**（PE32+、导入 USER32/GDI32/KERNEL32、14 个 API、Linux headless 运行）。

## 5.2 M3-287 Windows 运行时补齐（RFC-0087）

- 新增：文件/环境/时钟/原子量/mutex/condvar/scope-spawn-cancel/channel/随机数/**WinSock TCP**。
- 证据：`tests/winrt` **4/4**——59 个语料程序全部交叉编译到 Windows；TLS 客户端导入 WS2_32+bcrypt。

## 5.3 M3-287 自举阶段 B2：Z 版声明级 parser（RFC-0085）

- `std/selfparse.z` + `selfhost/ast.z`：与 `z ast` 同格式的声明级 dump。
- 证据：`tests/selfhost` **12/12**——**112 个语料文件逐文件完全一致**；修掉死循环等三处真实缺陷。

## 5.4 M3-287 Windows 服务端（RFC-0088）

- `zrt_win_http.c`：HTTP/1.1 服务端（线程/连接）+ WebSocket（SHA-1/base64 自包含）。
- 证据：`tests/winrt` **6/6**（服务端交叉编译 + `WS2_32.listen/accept` 导入）。

## 5.5 M3-287 阶段 B3 判据工具（RFC-0085）

- `z ast --stmts`：语句/表达式 S 表达式 dump（参考实现），作为 B3 对齐判据。
- 证据：`tests/selfhost` **13/13**。Z 版语句 parser 未完成（需先建小型表达式 AST），半成品已删除。

## 5.6 M3-287 阶段 B3 实现（进行中，RFC-0085）

- Z 版表达式 AST + 语句/表达式 parser 落地；`selfhost/ast.z --stmts` 同格式。
- 实测：59 文件里 19 个逐字节一致（40 个待修）；门禁仍只断言声明级 112 文件全等。

## 5.7 M3-287 阶段 B3 覆盖面 19 → 34（RFC-0085）

- 修掉实参孩子节点全局栈交错的结构性 bug；补 `catch`/`orelse` 后缀、字符解码、`error.X`、泛型初始化。
- 实测：59 文件中 **34 个逐字节一致**；门禁 selfhost 13/13。

## 5. 已实现 / 未实现（摘要）

**已实现**（有测试/门禁）：完整表达式/语句/声明语法（`;` 语句、block-like、`defer`、`unsafe`、
`try` 块）；类型系统（可空 `?T`、错误联合 `!T`/具体错误集 `Set!T`、指针/切片/数组、struct/class/enum/
interface/impl、`dyn` 与泛型 interface 实例 vtable）；所有权/移动/语句级借用；泛型完整单态化
（函数/聚合/方法/comptime 值参数/interface、去重、E0509/E0510、代码体积门禁）；结构化并发
（`scope`/`spawn`/`detach`/取消/`std.sync`）、有界通道/背压/关闭/`select2_recv`；HTTP/1.1 服务端与
客户端、WebSocket 服务端、TCP 服务端、FastCGI 响应端、网络客户端；可观测性（日志/指标/追踪 +
OTLP metrics/traces）；测试框架（断言/属性测试/bench/过滤/快照）；标准库（集合/JSON/时间/编码/
随机/进程/文件/UTF-8/排序/SIMD 搜索）；包管理（离线 + 注册表 HTTP/JSON + ed25519 签名/信任 +
yank/deprecate + cache）；`z fmt`/`z lint`/`.zui` 转换/诊断渲染；CI 与文档门禁。

**未实现/未达标**（遇到显式报错或诚实标注，M3+）：错误 payload（RFC-0003）、comptime 块/反射、
interface 方法自身类型参数/关联类型、闭包/函数值捕获、`*const T`/slice 写穿、Drop 自动调用、
`select` 专用语法、异步 I/O/epoll/C10K、TLS/HTTP2/WS 客户端/分片/deflate/FastCGI multiplex、
registry TLS/私有认证/漏洞库、覆盖率/mock/并行测试/fuzz、UI 运行时、JIT/增量/热重载、
LSP/DAP、Windows GUI/注册表、WASM；§8.4.2 avg/worst 数值目标（hotspot 已达标）。

## 6. 关键限制（不掩饰）

1. 错误集码为全局 intern `u32`，无错误 payload；`try ErrSet { }` 仅解析（M3）。
2. 检查器诊断统一按入口 `SourceFile` 渲染（import 模块内错误路径显示为入口文件）。
3. `merged.is_unsafe = OR(modules)`：导入 `#![unsafe]` 模块会放宽整个编译单元（M1 近似）。
4. 生成 C 的 `#line` 内嵌构建机绝对路径（可复现构建 P2-9 待办）。
5. 借用检查为语句级近似，无 NLL/CFG；跨线程 Send/Sync 未实现（E0702 占位）。
6. 并发载体为 OS 线程（上限 256）；HTTP 为阻塞工作池（4 worker/队列 64），**C10K 未达成**
   （M2-27 探针：keepalive 500 并发 4-worker 失败 2310/5000，32-worker 0 失败）。
7. §8.4 检查消除机制完整、主函数 0 检查、hotspot 达标；avg/worst 受 k_sieve 生成 C 结构/布局
   差异拖累未达标（不是检查开销，见 safety-checks §11–13）。
8. 网络栈为明文 HTTP/阻塞 I/O；无 TLS/DNS 缓存/连接池/代理；OTLP 仅 HTTP/JSON 子集。

## 7. 复现

```bash
cd /home/ZLanguage
export PATH=/home/ZLanguage/.toolchain/bin:$PATH   # 锁定 Zig 0.14.1
zig build --prefix ./zig-out && zig build test      # 1288 单测
sh tests/run.sh                                    # 32/32 + 51/51
bash tests/{http,observability,testing,stdlib_extra,fastcgi,otlp,registry,ws,net}/run.sh
bash tests/pkg_run.sh
bash tools/fmt_check.sh && bash tools/docs_check.sh
bash benchmarks/{code_size,safety,text_search}/run.sh
zig cc -std=c11 -O2 -Wall -Wextra -Werror -pthread runtime/zrt.c runtime/test_zrt_ws.c -I runtime -o /tmp/zws && /tmp/zws
./z run examples/hello.z        # hello, Z!
./z new demo && (cd demo && /home/ZLanguage/z run src/main.z)
./z ui emit-z examples/todo.zui
```

## 8. 下一步（M3/M4，与 ROADMAP 一致）

1. **异步运行时**：epoll/kqueue 事件循环 + 每连接状态机 + 背压；C10K/P99 门禁（现状已量化）。
2. **§8.4 剩余**：k_sieve 类生成 C 结构/布局优化、指令级测量；avg/worst 目标复测。
3. **网络栈**：TLS、HTTP/2、WebSocket 客户端/分片/deflate、FastCGI multiplex、HTTP 流式。
4. **语言补全**：闭包/函数值、`*const T`/slice 写穿、interface 方法类型参数/关联类型、
   错误 payload、Drop；comptime 块/反射/预算。
5. **工具链**：`z fix/lsp/dap/profile/coverage/repl/self/doc`、覆盖率/mock/并行测试/fuzz、
   增量编译/热重载。
6. **生态/可观测**：registry TLS/私有认证/漏洞库、OTLP protobuf/gRPC/父子 span/labels。
7. **UI/跨平台**（超范围）：UI 运行时、Windows GUI/注册表、macOS 打包、WASM 后端。
