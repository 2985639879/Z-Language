# Z 语言工具链 — 最终合规报告（v8.0 子集实现，M3-6）

- 日期：2026-11-08（M3-6）
- 规范基线：[`language-spec/Z-Language-Spec-v8.0.md`](../language-spec/Z-Language-Spec-v8.0.md)（1362 行 v8.0）
- 代码基线：本仓库 `main`（提交历史见 `git log`；每个里程碑均有独立提交）
- 验证平台：**Linux x86_64**（musl 静态链接，Zig 0.14.1 + `zig cc`，无第三方依赖）
- 分级图例：**✅ 已实现并验证** / **🟡 部分实现（含明确边界）** / **⛔ 未实现（M3/超范围）**

> 本报告与 [`spec-compliance.md`](spec-compliance.md) 配套：本文件给出**最终结论与剩余清单**；
> `spec-compliance.md` 给出**逐章节证据矩阵**。所有数字均来自可复现命令，未达标项如实标注。

## 1. 一句话

实现了一个可自举运行的 Z 语言工具链：`.z` 源码 → lexer → parser(AST) → 语义检查
（类型/所有权/借用/错误联合/可空/泛型/dyn）→ C99 → `zig cc`（musl 静态）→ **自包含二进制**；
涵盖 M1 语言子集与后续 M2 的语言特性、标准库、包管理、并发、HTTP、可观测性、测试框架，
并保持每轮门禁全绿（单测、正向/负向 e2e、格式化、运行时自测、基准）。

## 2. 验收证据（最终一轮，真实输出）

| 门禁 | 命令 | 结果 |
|---|---|---|
| 编译器构建 | `zig build --prefix ./zig-out` | ✅ `zig-out/bin/z` |
| 编译器单测 | `zig build test` | ✅ **1378 项**，exit 0 |
| 端到端（正向） | `sh tests/run.sh` | ✅ **29/29**，stdout 与 `.expected` 逐字节一致 |
| 端到端（负向） | `sh tests/run.sh` | ✅ **51/51**，exit 1 + 预期诊断码 |
| 标准库/HTTP/可观测/测试框架/包管理 e2e | `tests/{http,observability,testing,stdlib_extra,fastcgi,otlp,registry,ws,net}/run.sh`、`tests/pkg_run.sh` | ✅ HTTP 40×3、obs 18×3、testing 11/11、stdlib_extra 29/29、fastcgi 10/10、otlp 13/13、registry 26/26、ws 13/13、net 19/19、pkg 14/14 |
| 格式化门禁 | `bash tools/fmt_check.sh` | ✅ 180 文件 canonical + 幂等 + **format→parse** |
| 运行时 C（-Werror） | `zig cc -std=c11 -O2 -Wall -Wextra -Werror -c runtime/zrt.c` | ✅ 0 warning |
| 运行时自测 | `runtime/test_zrt*.c` | ✅ 并发 274、HTTP 91、net 47、ws 54、tcp 43、legacy 533 checks / 0 failures |
| 代码体积门禁 | `bash benchmarks/code_size/run.sh` | ✅ PASS（A 生成 C 行/B 二进制双指标；M2-24 runtime 与 M2-27 std.text 增长经评审更新基线，阈值 5%/10%） |
| 文本搜索基准 | `bash benchmarks/text_search/run.sh` | ✅ EXIT 0（SIMD 20.9–22.4 GB/s，vs 纯标量 10.8–20.7×、vs libc 0.89–0.95×，6 模式三方一致） |
| 安全检查开销 | `bash benchmarks/safety/run.sh` | 🟡 EXIT 0（方法学 v4，3 次独立）；**hotspot −0.77%–+0.65%（3 次全达标）**；avg +8.24%–8.86%（≤5% ✗）、worst k_sieve +37.17%–40.67%（≤8% ✗，生成 C 结构差异）；见 §4 与 safety-checks §12–13 |
| HTTP 基准 | `bash benchmarks/http/run.sh` | ✅ EXIT 0（keep-alive 单连接 5,378 req/s、p50 161.8µs；并发 8 → 185.9 req/s，阻塞池限制；信息性，非门禁） |
| 产物自包含 | `file $(./z build …)` | ✅ `ELF 64-bit … statically linked` |

## 3. 里程碑与语言/工具链覆盖

| 里程碑 | 内容 | 证据 |
|---|---|---|
| M1 / M1.1 | lexer/parser/checker/codegen/CLI；语句 `;` 终结 | RFC-0001 / ADR-0004 |
| M2-1 | 具体错误集 `error Set {...}` / `Set!T` / 穷尽 match | RFC-0002 |
| M2-2 / M2-3 | 泛型函数单态化 + 去重；泛型聚合/enum/实例方法 | RFC-0004 / RFC-0005 |
| M2-4 / M2-14 | 安全检查消除（含守卫感知 BCE + LICM-lite）与开销基准 | [`safety-checks.md`](safety-checks.md) |
| M2-5 | `dyn Interface` 动态分发（胖指针/版本化 vtable/thunk）、接口一致性 E0704–E0706 | RFC-0006 |
| M2-6 | turbofish / 显式 struct init / `@sizeOf(T)` / 泛型方法 | RFC-0007 |
| M2-7 | 单态化预算 E0510 + 代码体积门禁 | §5.4 |
| M2-8 | 离线包管理 `z pkg`（锁文件/树哈希/SBOM/跨包 import） | RFC-0008 |
| M2-9a/b | 结构化并发（scope/spawn/detach/取消/原子/Mutex）、有界通道/select2/背压 | RFC-0009 / RFC-0010 |
| M2-10 | HTTP/1.1 服务端（有界池/keep-alive/chunked/路由/超时/优雅停止）+ 函数指针回调 | RFC-0011 |
| M2-11 | 可观测性 v1（结构化日志/指标 Prometheus/请求追踪） | RFC-0012 |
| M2-12 | 测试框架扩展（`#[should_panic]/#[ignore]/#[bench]`、`--filter/--iters`、断言/属性测试） | RFC-0013 |
| M2-13 | 标准库扩展（集合/JSON/时间/编码/随机/进程/文件） | RFC-0014 |
| M2-15 | §8.4 测量方法学 v2（手写 C 基线，历史 A/B 噪声修正） | §4 + `safety-checks.md` §8 |
| M2-16 | §8.4 checked 算术消除（索引元素值域→累加器证明；avg +22.24%→+10.88%） | §4 + `safety-checks.md` §8 |
| M2-17 | 常量界守卫/trip-count/% 值域/字段不动点（avg +10.88%→+5.85%；struct 达标 −1.26%） | §4 + `safety-checks.md` §9 |
| M2-18 | §8.4 方法学 v3（手写 C 锚点等价修复；hotspot +0.63% 达标，k_sieve 暴露结构差异） | §4 + `safety-checks.md` §10 |
| M2-19 | `comptime N: usize` 值参数 + `[N]T`（RFC-0015；两实例/@sizeOf/负向 5 组） | `m1-report.md` 4.20 |
| M2-20 | §8.4 范围下标/const 传播/trip-count checked 加消除（主函数 0 检查；st 124/121） | safety-checks §11 |
| M2-21 | 网络客户端（TCP/HTTP client）+ OTLP 指标导出（RFC-0016） | `tests/net` 19/19 |
| M2-22 | §8.4 方法学 v4（循环形态对齐+taskset+3×21 轮）：hotspot 达标；k_sieve 归因生成 C 结构 | safety-checks §12–13 |
| M2-23 | 注册表 HTTP/JSON 协议 + ed25519 签名（RFC-0017） | `tests/registry` 26/26（M2-26 后含 yank） |
| M2-24 | WebSocket 服务端（RFC 6455 子集，RFC-0018） | `tests/ws` 13/13 |
| M2-25 | 泛型 interface/impl/dyn（RFC-0019） | `tests/cases/generic_interfaces.z`；29/29 + 51/51 |
| M2-26 | TCP/FastCGI、快照测试、yank/deprecate、OTLP traces（RFC-0020） | fastcgi 10/10、otlp 13/13、testing 11/11、registry 26/26 |
| M2-27 | UTF-8 最小支持 + C10K 探针（RFC-0021） | stdlib_extra 29/29；C10K 探针诚实未达标 |
| M3-1 | std.crypto/cli/mem-collections + http_ext 语义层 + `z bench/doc/fix`/`z build -g`（RFC-0022） | stdlib_extra 41/41、http_ext 3/3(42 断言)、tools 11/11 |
| M3-2 | epoll HTTP reactor（1000 并发 keep-alive）+ 裸指针/Send-Sync + 限流/池/Secrets + §18 Lint（RFC-0023） | epoll 36/0、http 40×3、stdlib_extra 46/46、lint 7/7 |
| M3-3 | fuzz/diff/fixture + std.frontend + E0501 约束 + z fmt 配置 + EPOLLOUT 响应队列（RFC-0024） | testing 14/14、frontend 17/17、checker 331、tools 25/25 |
| M3-4 | 覆盖率插桩 + z coverage report + 分配门禁 + Zig std 基线 + serialize/i18n（RFC-0025） | coverage 8/8、alloc PASS、Z/Zig 短模式 9.3–12.1×、stdlib_extra 53/53 |
| M3-5 | CI 门禁补齐（等价/双模式/注册表/Lint/高并发）+ edition + 多 reactor（RFC-0026） | equiv 5/5、dual 5/5、registry 24/24、lint 0 error、gate PASS、multi 65/0 |
| M3-6 | 行级覆盖率 + §6.6 错误 Lint + SHA-1/Base64/URL/RFC3339（RFC-0027） | coverage 10/10、lint 13 测试、stdlib_extra 61/61 |

## 4. §8.4 安全检查开销（P0 硬指标）— 诚实结论

- **机制交付 ✅**：消除 pass（归纳 BCE/常量索引/切片合并/重复去重/字面量折叠/值域溢出证明/
  循环不变式/守卫感知 BCE/LICM-lite/cold panic）、`z build --stats`（emitted/eliminated + C 行数）、
  `--ablate-checks`（仅研究用，产品默认永不禁用检查）、6 kernel 基准套件。
- **消除率**：6 kernel 合计 **147 emitted / 97 eliminated（66%）**；`--stats` 与生成 C 逐 kernel
  交叉校验一致；三模式 checksum 一致。
- **§8.4.2 目标**（与手写 C 对比：avg ≤5%、worst ≤8%、热点 ≤3%）：**未达标**。
  M2-14 复测（旧 A/B 方法）avg +19.23% / worst +59.03% / hotspot +13.72%；复核确认该 A/B 的
  kernel 热循环 check 调用为 0，safe 与 ablated 生成 C 逐字节相同，差异来自**冷代码布局/对齐**
  （方向不稳定，k_sieve 甚至负开销），**不是检查指令开销**。
- **方法学 v2（手写 C 基线，M2-15 建立）+ M2-16/M2-17 消除优化后的最终结论**：以**手写 C** 为
  基线、同 `zig cc` 旗标（`-O2 -pthread -static -falign-functions=32 -falign-loops=32`）/同
  runtime 对象，三变体（safe / ablated / handwritten）交错 11 轮测量，三模式 checksum 硬校验。
  - **M2-16**：索引元素类型值域进入累加器证明（`sum += xs[i]`/归纳计数器在已证明范围内免 checked）。
  - **M2-17**：常量界守卫事实（`i < C` 对 `[C]T` 维度）、trip-count/归纳范围（含 `while (p*p < N)`）、
    `% C` 值域与字段不动点（`cells[i].v=(v+w+i)%1000` → v∈[0,999]）、`m[i][j]` 直接下标消除临时量。
  M2-17 当轮数据（后被 M2-22 v4 取代，`benchmarks/safety/results.md`）：
  | kernel | safe vs 手写 C | ablated vs 手写 C |
  |---|---|---|
  | k_array_sum | −0.72% | −2.33% |
  | k_matrix | **+20.33%** | +17.79% |
  | k_string_scan（热点） | **+8.03%** | +7.17% |
  | k_sort | +0.76% | −1.27% |
  | k_struct_loop | **−1.26%** | +14.23% |
  | k_sieve | +7.96% | −20.84% |

  **M2-18 方法学 v3（手写 C 锚点等价修复）**（safe vs hand）：k_array_sum −21.74%、
  k_matrix **+5.62%**、k_string_scan **+0.63%**、k_sort −2.31%、k_struct_loop −3.11%、
  k_sieve **+40.56%** → avg +8.28%、worst +40.56%、hotspot +0.63%（达标）。
  **M2-20 检查消除完成**：范围事实→下标边界消除、`const NAME` 常量传播、trip-count→checked 加
  消除；`--stats` 124/121；array/matrix/string/struct/sieve 主函数区域 **0 检查/0 checked 算术**
  （仅冷分支 `zrt_print`）。
  **M2-22 方法学 v4（循环形态对齐 + taskset + 21 轮 × 3 次独立测量）最终数据**：
  avg **+8.24%–+8.86%**（≤5% ✗）、worst k_sieve **+37.17%–+40.67%**（≤8% ✗）、
  hotspot k_string_scan **−0.77%–+0.65%**（≤3% ✓ **3 次全部达标**）；5/6 kernel 已对齐（±7% 内）。
  **诚实归因**：k_sieve 生成 C 主函数已无任何检查/checked 算术，且同一次测量中 safe（813.6ns）
  **快于** ablated（1235.1ns）、IQR 很窄 → 剩余 +37~41% 是 **Z 生成 C 相对手写 C 的结构/可优化性
  差异**（数组包装结构/作用域分块/链接布局等），**不是检查开销**；avg/worst 数值目标受此单一
  kernel 拖累仍未达标。hotspot 达标 ✓。
  **hotspot 已达标**；k_sieve 暴露为真实剩余检查开销（safe 1317 vs ablated 945 vs hand 937 ns；
  ablated≈hand），matrix/string 在锚点等价后分别降至 +5.62%/+0.63%（此前差异主要来自锚点不等价）。
  逐轮 avg：+22.87%（M2-4）→ +22.24%（M2-15）→ +10.88%（M2-16）→ +5.85%（M2-17，锚点不等价）→
  **+8.28%（M2-18 v3 诚实口径）**；hotspot 由 +33.71% 降至 **+0.63%（达标）**。
  **归因更新**：matrix/string 的剩余 gap 中 safe↔ablated 仅差 +2.5pp / +0.6pp，即**不是检查开销**，
  而是 clang 对 Z 生成 C 的内层循环未展开（手写 C 展开 2×；冷路径 `@print("")` 调用影响），
  属代码生成结构/编译器行为差异，无法靠继续消除检查解决；需 M3 调整生成 C 的循环形态/冷路径布局
  或基准方法学（文档 §9 已记录）。
- 剩余优化（M3）：更通用区间分析（非收敛/数据相关累加器）、完整 LICM、CheckedSlice、跨块
  CSE、手写 C 基线纳入 CI 门禁；quick 模式噪声大仅作 smoke。

## 5. 诚实剩余清单（未实现 / 部分实现）

### 5.1 语言/编译器

| 规范项 | 状态 | 说明 |
|---|---|---|
| §4.2 Drop 自动调用 | ⛔ M3 | 规范 §4.2.5 禁止隐式析构，只提供显式 `defer x.drop();`（符合规范） |
| §5.2 `comptime N: usize` 值参数 | ✅ | **M2-19（RFC-0015）**：`Buf<T, comptime N: usize>`、`[N]T`、显式值实参、两实例/@sizeOf、负向 5 组；值实参仅 usize 字面量且不可推断（M3 可扩展） |
| §5.2 泛型 interface / 泛型 impl | ✅ | **M2-25（RFC-0019）**：`interface Container<T>`、`impl Container<i32> for Box<i32>`、`dyn Container<i32>` 实例 vtable（两 T 实例独立、e2e 29/29+51/51）；interface 方法自身类型参数/关联类型 = M3 |
| §4.1 `*const T`、slice 可变写穿、类字段指针算术 | ⛔ M3 | 影响部分 std API 形态（`*mut u8` 缓冲等） |
| §7 函数值/闭包 | 🟡 | 函数指针（命名自由函数）与间接调用已支持；闭包/捕获/方法值 ⛔ M3 |
| §10.7 OTLP/OTel 导出 | 🟡 | M2-21 OTLP/HTTP JSON 指标导出（counter sum + histogram，`/v1/metrics`）+ M2-26 trace 导出（64 span 环形缓冲，`/v1/traces`，traceId/spanId/status，e2e 13/13）；protobuf/gRPC/TLS、父子 span、labels、重试/批量/压缩 = M3 |
| §10.7 labels/日志文件 sink/动态采样 | ⛔ M3 | 仅 v1（stderr logfmt/固定槽指标/单 span） |
| §8.4.2 开销目标 | 🟡 未达标 | 机制完整、主函数 0 检查、hotspot 达标；avg +8.24–8.86%/worst k_sieve +37–41%（生成 C 结构归因），见 §4 与 safety-checks §12–13 |
| 内联汇编 / `asm` | ⛔ M3 | 未实现 |

### 5.2 并发/网络

| 规范项 | 状态 | 说明 |
|---|---|---|
| §10.2 异步 I/O 运行时 + 有界工作线程池 | ⛔ M3（已量化） | 当前 `spawn`=OS 线程；**M2-27 C10K 探针**：close 1000 并发全成功、keepalive 500 并发 4-worker 失败 2310/5000（32-worker 0 失败）、1000 连接批次仍失败 → C10K 未达成，阻塞工作池/无 epoll 的结构限制已诚实记录 |
| §10.1.3 `select` 专用语法/动态通道集合 | ⛔ M3 | 提供 `select2_recv`（显式优先级） |
| §10.1.3 无界通道 | ⛔ 规范禁止默认 | 仅提供有界通道 |
| §10.4.2 高并发 QPS/P99 门禁 | ⛔ M3 | 待异步运行时 |
| §15.2 WebSocket | 🟡 服务端已实现 | **M2-24（RFC-0018）：RFC 6455 基本子集（握手/masked 帧/text·binary·ping·pong·close/协议错误关闭）**；客户端 WS、分片重组、deflate、TLS(wss) = M3 |
| §15.2 FastCGI | 🟡 响应端已实现 | **M2-26（RFC-0020）：FCGI 1.0 记录响应端（BEGIN/PARAMS/STDIN→STDOUT/END，e2e 10/10）**；multiplex/长连接池/异步 = M3 |
| §15.2 TLS / HTTP/2 | ⛔ M3 | 仅 HTTP/1.1（阻塞池，见 RFC-0011） |
| §15.2 流式请求/响应 | ⛔ M3 | 请求 ≤1MiB、响应 ≤8MiB 拷贝缓冲 |

### 5.3 包管理/生态

| 规范项 | 状态 | 说明 |
|---|---|---|
| §13.3 注册表网络协议、真实 publish | 🟡 | M2-23 HTTP/JSON registry + ed25519 签名/信任 + cache（e2e 16/16）+ **M2-26 yank/deprecate（协议/命令、add 跳过 yanked、deprecated 警告；registry e2e 26/26）**；TLS/https、重试/代理/私有认证、undeprecate = M3 |
| 签名密钥托管、在线漏洞库扫描 | 🟡 签名已实现 | **M2-23：ed25519 keygen + 包签名 + 信任验证**；密钥托管/在线漏洞库仍 M3（`audit` 明确提示无漏洞库） |
| `[zig-dependencies]` URL 下载 | ⛔ M3 | 仅清单/lock/SBOM 记账 + A/B 级别 |
| 完整 TOML、per-module 预算 | ⛔ M3 | 子集实现 |

### 5.4 测试/工具/可观测

| 规范项 | 状态 | 说明 |
|---|---|---|
| §19.1 快照/mock/覆盖率/并行测试/`#[fuzz]`/`#[diff_test]` | 🟡 快照已实现 | **M2-26 `test_snapshot`（tests/snapshots + Z_UPDATE_SNAPSHOTS，e2e 11/11）**；mock/覆盖率/并行/fuzz/diff_test = M3 |
| §19.2 门禁 9–24 | 🟡 部分 | 已接入 e2e/专项/包管理/格式化/代码体积/安全/运行时/文档一致性门禁；C10K、覆盖率等依赖 M3 能力的门禁未接入 |
| §17 LSP/DAP/doc 生成/覆盖率工具 | ⛔ 超范围（M4） | 未实现 |
| §11.1 UI 运行时 / §11.2 Vue-SFC/HTML 模板/XSS 自动转义 | 🟡/⛔ | `.zui` 编译期转换已实现；无头 UI 运行时/模板引擎/XSS 自动转义 ⛔ M3 |
| §10.7 审计合规存储/脱敏策略框架 | ⛔ M3 | 仅 `audit` helper 与文档约定 |

### 5.5 跨平台 / 超范围（明确未实现）

| 项 | 状态 |
|---|---|
| **Windows GUI / 注册表 / Win32 集成** | ⛔ 超范围（Linux 工具链） |
| macOS / 其他平台 ABI 与打包（MSI/DMG 等） | ⛔ 超范围 |
| JIT / 增量编译 / 热重载 | ⛔ 超范围（规范 M4 目标）；当前为 C99 静态编译 |
| LSP / DAP / IDE 插件 | ⛔ 超范围 |
| 公共注册表/官方包仓库 | ⛔ 超范围 |
| WebAssembly 后端 | ⛔ 超范围 |
| 正式性能认证（C10K/P99 门禁、OTLP 指标认证） | ⛔ M3 |

## 6. 风险与后续（M2→M3 路线）

1. **§8.4 开销**：M2-27 已完成检查消除（主函数 0 检查）与 v4 稳定测量（hotspot 达标）；剩余
   k_sieve 差异经三方对照为生成 C 结构/布局而非检查开销，avg/worst 目标未达标；M3 做生成 C
   循环形态优化/指令级测量并把 v4 基线纳入 CI。
2. **异步运行时**：epoll/kqueue 事件循环 + 每连接状态机 + 背压，保留 `scope/spawn` 语义；
   M2-27 C10K 探针给出容量边界，之后接入 C10K/P99 门禁与 HTTP 流式。
3. **语言补全**：闭包/函数值、`*const T`/slice 写穿、interface 方法自身类型参数/关联类型、
   Drop 自动调用（若规范修订）；`comptime N` 与泛型 interface 已实现（M2-19/M2-25）。
4. **生态**：注册表 TLS/私有认证/漏洞库、完整 TOML、`z lsp`。
5. **可观测**：OTLP protobuf/gRPC、父子 span、labels、日志文件 sink、动态采样、审计存储。

## 7. 复现

```bash
export PATH=/home/ZLanguage/.toolchain/bin:$PATH
zig build --prefix ./zig-out          # 构建 z
zig build test                        # 1288 项单测
sh tests/run.sh                       # 27 正向 + 42 负向
bash tests/http/run.sh                # HTTP e2e 40×3
bash tests/observability/run.sh       # 可观测 18×3
bash tests/testing/run.sh             # 测试框架 7/7
bash tests/stdlib_extra/run.sh        # 标准库扩展 22/22
bash tests/pkg_run.sh                 # 包管理 14/14
bash tools/fmt_check.sh               # 116 文件 canonical+幂等+parseable
bash benchmarks/safety/run.sh         # §8.4（诚实数字见 §4）
bash benchmarks/text_search/run.sh    # 文本搜索
bash benchmarks/code_size/run.sh      # §5.4 体积门禁
bash benchmarks/http/run.sh           # HTTP 基准
```

## 8. 结论

- **P0 语言/工具链能力（Linux 可实现的子集）已落地并验证**：编译管线、所有权/借用/错误集/
  可空/泛型/dyn/comptime 值参数/泛型 interface、包管理（离线+注册表+签名+yank）、结构化并发+通道、
  HTTP 服务端/客户端/WebSocket/FastCGI、网络客户端+OTLP 指标/trace、可观测性、测试框架（属性/
  bench/快照）、标准库扩展（JSON/时间/编码/随机/进程/文件/UTF-8/集合），**1288 项单测 +
  29/29 正向、51/51 负向 e2e + 10 个专项 e2e 脚本全绿**，每轮有独立提交。
- **未达标项已如实披露/量化**：§8.4.2 开销目标（M2-27 检查消除完成，hotspot 达标；avg/worst 受
  k_sieve 结构/布局差异拖累未达标，见 §4）、§10.2 异步 C10K（M2-27 探针量化：keepalive 500 并发
  4-worker 失败 2310/5000）、§15.2 TLS/HTTP2/WebSocket 客户端、§13.3 注册表 TLS/私有认证/漏洞库、
  §19.1 覆盖率/mock/并行、§11 UI 运行时、跨平台 GUI/注册表/JIT/LSP 等（§5）。
- 所有"未实现"均以**显式诊断/offline 错误/文档标注**呈现，不静默降级（§23.1 诚实原则）。
