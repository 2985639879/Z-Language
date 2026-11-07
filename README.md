# Z 语言与工具链（M1）

> 设计规范：[`language-spec/Z-Language-Spec-v8.0.md`](language-spec/Z-Language-Spec-v8.0.md)（v8.0，团队执行版）
> 当前里程碑：**M1.1 / M2-1 / M2-2 — 可运行的最小 Z 工具链**（设计见 [`docs/m1-language.md`](docs/m1-language.md)，语法变更见 [`rfcs/rfc-0001-semicolon-statements.md`](rfcs/rfc-0001-semicolon-statements.md)）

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
| 词法/语法（含 `;` 语句、error 集、`Set!T`） | ✅ | `zig test lexer/parser`：24 + 104 项 |
| 类型/所有权/错误/可空/泛型 检查 | ✅ | `zig test checker`：196 项；负向用例 23/23 |
| C99 后端 + 自包含二进制 | ✅ | `z build` 产出静态二进制；`--emit-c` 可审查 |
| 具体错误集 + 穷尽性检查（RFC-0002） | ✅ | E0606/E0607/E0608 负向用例；`errorsets.z` 端到端 |
| 泛型函数完整单态化 + 去重（RFC-0004） | ✅ | `instantiate.zig` + `generics.z`；5 种 identity 实例、C 层去重 |
| 显式类型实参 / 泛型方法 / `@sizeOf(T)`（RFC-0007） | ✅ | turbofish、`Box<i32>{...}`、`Box<T>.with<U>`、sizeof(4/16/64)；去重证据 |
| 单态化预算 + 代码体积门禁（§5.4） | ✅ | `--stats monomorph`、E0510、`benchmarks/code_size` baseline（>5% REVIEW / >10% BLOCK） |
| 包管理最小闭环（RFC-0008） | ✅ | `z pkg add/verify/audit/sbom/publish --dry-run`、确定性 `z.lock`+树哈希、跨包 import；`tests/pkg_run.sh` 14/14 |
| 结构化并发 v1（RFC-0009） | 🟡 | `scope`/`spawn`/`detach`、协作式取消、`std.sync` 原子/Mutex；OS 线程载体 |
| 有界通道与背压（RFC-0010） | ✅ | `Channel<T>`/`channel_new`/`select2_recv`、关闭语义、背压、取消响应；e2e 3 次 sha256 一致 |
| HTTP/1.1 服务端（RFC-0011） | ✅ | 有界工作池、keep-alive/chunked/413/431、Router+中间件、优雅停止；e2e 40/40 ×3；keep-alive p50 164µs |
| 可观测性 v1（RFC-0012） | ✅ | 结构化日志（级别/logfmt/audit）、指标（Prometheus 文本）、请求 ID/追踪；e2e 18/18 ×3 |
| 测试框架扩展（RFC-0013） | ✅ | `#[should_panic]/#[ignore]/#[bench]`、`z test --bench/--filter/--iters`、`std.test` 断言/属性测试；e2e 7/7 |
| 标准库扩展（RFC-0014） | ✅ | Vec/StringBuilder/StrMap/I64Map、JSON、time/ISO8601、hex/base64、rand、process(args/env/exit)、fs；stdlib_extra 22/22 |
| `comptime N` 值参数（RFC-0015） | ✅ | `Buf<T, comptime N: usize>`/`[N]T`/`Buf<i32,4>` 两实例、@sizeOf；e2e 28/28 + 负向 5 组 |
| 网络客户端 + OTLP 导出（RFC-0016） | ✅ | TCP/HTTP client（GET/POST）、OTLP/HTTP JSON 指标导出；`tests/net` 19/19 |
| 注册表协议 + 签名（RFC-0017） | ✅ | HTTP/JSON registry publish/add/update、ed25519 keygen/签名/信任验证、cache；`tests/registry` 16/16（https/yank M3） |
| WebSocket 服务端（RFC-0018） | ✅ | SHA-1 Accept/101 升级/masked 帧 text·binary·ping·pong·close；`tests/ws` 13/13（分片/TLS/客户端 M3） |
| 泛型 interface/impl/dyn（RFC-0019） | ✅ | `interface Container<T>` / `impl Container<i32> for Box<i32>` / `dyn Container<i32>` 实例 vtable；e2e 29/29 + 51/51 |
| TCP/FastCGI + 快照 + yank + OTLP traces（RFC-0020） | ✅ | TCP listen/accept、FastCGI 响应端、`test_snapshot`、`z pkg yank/deprecate`、OTLP `/v1/traces` |
| UTF-8 最小支持（RFC-0021） | ✅ | RFC 3629 严格 validate/len/decode/encode/boundary；stdlib_extra 29/29 |
| `dyn Interface` 动态分发 + 接口一致性（RFC-0006） | ✅ | vtable/thunk/`?dyn` e2e；静态与动态输出一致；E0704–E0706 负向 |
| 安全检查消除 pass（§8.4） | 🟡 | 方法学 v3 最终：**hotspot +0.63%（达标）**；avg +8.28%、worst k_sieve +40.56%（真实检查开销，M3）；见 compliance-report §4 | 消除率 66%（147→97），`--stats`/消融基准已建；**开销目标未达标**（avg +22.87%，见 `docs/safety-checks.md`） |
| 运行时（分配/panic/字符串/SIMD 搜索） | ✅ | `zig cc -Wall -Wextra -Werror` 零警告；三方差分一致 |
| `z check/build/run/test/fmt/lint/new/ui/version` | ✅ | 端到端用例 27/27、负向 42/42 |
| 标准库 M1 子集（io/core/text/mem/sort） | ✅ | `tests/cases` 覆盖；算法注册表已建 |
| 格式化（.z/.zui） | ✅ | 95 文件 canonical + 幂等 + format→parse 门禁；`tools/fmt_check.sh` |
| 文本搜索基准 | ✅ | SIMD 对纯标量 4.6–11.5×，与 libc 同量级（见 `benchmarks/text_search/results.md`） |
| 错误 payload、并发、包管理、.zui 运行时、JIT/增量、LSP/DAP、泛型聚合/方法 | ⛔ M2+ | 见 [`ROADMAP.md`](ROADMAP.md)，遇到即显式报错 |

编译器单元测试合计 **1234** 项（token 1 / types 2 / lexer 25 / parser 126 / instantiate 144 /
checker 300 / codegen 34 / pipeline 373 / pkg 22 / fmt 193 / zui 19）。M1 交付报告见 [`docs/m1-report.md`](docs/m1-report.md)；逐节实现状态见
[`docs/spec-compliance.md`](docs/spec-compliance.md)，诊断码见 [`docs/diagnostics.md`](docs/diagnostics.md)。

## 仓库结构

见 [`AGENTS.md`](AGENTS.md) §2 与规范 §21。团队协作规则、诊断码约定、构建命令也在 AGENTS.md。
