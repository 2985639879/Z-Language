当前门禁：单测 **1708**（编译器 18 个 test binary；IDE 另 103，合计 1811）、正向 e2e **57/57**、负向 e2e **83/83**、fmt **345 文件**（详见下方矩阵与 `docs/m1-report.md` §2）。

# Z 语言与工具链（M3-288）

> 设计规范：[`language-spec/Z-Language-Spec-v8.0.md`](language-spec/Z-Language-Spec-v8.0.md)（v8.0，团队执行版）
> 当前里程碑：**M3-288**（M1 = 可运行最小工具链，M2 = 语言/运行时/工具链/生态补齐）
> 诚实状态矩阵：[`docs/spec-compliance.md`](docs/spec-compliance.md) · 交付报告：[`docs/m1-report.md`](docs/m1-report.md) ·
> 最终合规结论：[`docs/compliance-report.md`](docs/compliance-report.md) · 文档总索引：[`docs/INDEX.md`](docs/INDEX.md)

Z 是一门编译型、显式错误、显式所有权、安全默认的系统语言，宿主实现语言为 Zig（锁定 0.14.1）。
完整链路：

```text
.z 源文件 ─► lexer ─► parser ─► 语义检查(类型/所有权/错误/可空/泛型) ─► C99 ─► zig cc ─► 自包含静态二进制
```

## 快速开始

```bash
./z version                 # 工具链信息
./z new demo && cd demo     # 脚手架
./z run src/main.z          # 编译并运行
./z check src/main.z        # 只做检查
./z test tests/cases        # 跑 #[test]
./z fmt --check examples    # 格式检查（唯一权威）
```

构建编译器本身：

```bash
export PATH=/home/ZLanguage/.toolchain/bin:$PATH
zig build                         # 产物 zig-out/bin/z 与 zig-out/bin/zide
zig build test                   # 编译器 + IDE 单测（IDE 走 ide/src/test_root.zig）
./zig-out/bin/zide               # 官方 IDE（独立程序；Windows 上为 zide.exe）
```

## 已实现能力（M2-27，实测非声明）

| 能力 | 状态 | 证据 |
|---|---|---|
| 词法/语法（`;` 语句、error 集、`Set!T`、类型/聚合/泛型/interface） | ✅ | lexer 25 / parser 131 / instantiate 150 单测；正向 32/32 |
| 类型/所有权/错误/可空/泛型/interface 检查 | ✅ | checker 311 单测；负向 59/59 |
| C99 后端 + 自包含静态二进制 | ✅ | `z build` 静态产物；`--emit-c` 可审查；`-Wall -Wextra -Werror` 0 warning |
| 具体错误集 + 穷尽性（RFC-0002） | ✅ | E0606/E0607/E0608 负向用例；`tests/cases/errorsets.z` |
| 泛型函数/聚合/方法/完整单态化 + 去重（RFC-0004/0005/0007） | ✅ | pipeline 392、codegen 36 单测；`generics*.z` |
| `comptime N: usize` 值参数 + `[N]T`（RFC-0015） | ✅ | `Buf<i32,4>`/`<i32,8>` 两实例、`@sizeOf` 24/40；e2e + 负向 5 组 |
| 泛型 interface/impl + `dyn Container<T>` 实例 vtable（RFC-0019） | ✅ | 两 T 实例、static/dyn 一致、sizeof 16；e2e 32/32 + 59/59 |
| `dyn Interface` 动态分发 + 接口一致性（RFC-0006） | ✅ | vtable/thunk/`?dyn`；E0704–E0706 负向 |
| 单态化预算 + 代码体积门禁（§5.4） | ✅ | `--stats monomorph`、E0510；`benchmarks/code_size`（A 行/B 二进制） |
| 结构化并发 v1（RFC-0009）：`scope`/`spawn`/`detach`/取消/`std.sync` | ✅ | runtime concurrency 274 checks；`tests/cases/concurrency.z` |
| 有界通道与背压（RFC-0010）：`Channel<T>`/`select2_recv`/关闭 | ✅ | `tests/cases/channels.z`；3 次 sha256 一致 |
| HTTP/1.1 服务端（RFC-0011）：keep-alive/chunked/路由/中间件/有界池 | ✅ | e2e 57/57 ×3；keep-alive p50 ~164µs |
| HTTP 客户端 + TCP 客户端（RFC-0016） | ✅ | net e2e 19/19；runtime net 47 checks |
| WebSocket 服务端（RFC-0018，RFC 6455 子集） | ✅ | ws e2e 13/13（握手/Accept/masked 帧/ping-pong/close/超长拒绝） |
| TCP 服务端 + FastCGI 响应端（RFC-0020） | ✅ | tcp 43 checks；fastcgi e2e 10/10 |
| 可观测性（RFC-0012）+ OTLP 指标/trace（RFC-0016/0020） | ✅ | obs e2e 18/18 ×3；`/v1/metrics` + `/v1/traces` e2e 13/13 |
| 测试框架（RFC-0013）：`#[test]`/`#[should_panic]`/`#[ignore]`/`#[bench]`/过滤/属性测试/快照 | ✅ | testing e2e 11/11；`Z_UPDATE_SNAPSHOTS` |
| 标准库（RFC-0014 + 0021）：集合/JSON/时间/编码/随机/进程/文件/UTF-8 | ✅ | stdlib_extra 32/32；UTF-8 RFC 3629 严格校验 |
| 包管理（RFC-0008/0017/0020）：离线 + 注册表 HTTP/JSON + ed25519 签名 + yank/deprecate | ✅ | pkg 单测 28、离线 e2e 14/14、registry e2e 26/26 |
| 安全检查消除 pass（§8.4） | 🟡 | 消除机制完整、主函数 0 检查、**hotspot 达标 +0.63%**；avg +8.24–8.86%/worst k_sieve +37–41% 未达标（归因生成 C 结构，见 `docs/safety-checks.md`） |
| `z` CLI：`version/check/build/run/test/fmt/lint/new/ui/pkg/**ide**` | ✅ | `--help`/退出码 0/1/2；格式化 262 文件 canonical |
| **官方 IDE（M3-70，独立程序 `zide`）**：Win32 原生单 `zide.exe`（GDI 真字体 + DPI、零依赖，**不是 `z` 的子命令**） | ✅ | 多标签/多光标编辑、代码折叠、编译器同源高亮+诊断、补全/悬停/跳转定义/引用、`z fmt` 格式化、项目树+git 标记、全局搜索、任务面板（check/build/run/test/lint）、内嵌终端、面包屑、右键菜单、命令面板、深浅主题；`zig build -Dtarget=x86_64-windows-gnu` 产出 `z.exe` 与 `zide.exe`（各自独立可执行文件，IDE 只共享语言服务 `compiler/src/langsrv/`）；无窗口验证 `zide --selftest` 8/8 + `tests/ide/smoke.sh` |
| 文档/流程：规范矩阵、诊断目录、ABI、RFC/ADR、CI | ✅ | `docs/`、`rfcs/`、`adr/`、`.github/workflows/ci.yml` |

**明确未实现/未达标**（见 [`docs/spec-compliance.md`](docs/spec-compliance.md) 与
[`docs/compliance-report.md`](docs/compliance-report.md) §5）：§8.4.2 avg/worst 数值目标、
§10.2 完整异步 I/O（io_uring/TLS/HTTP2）、WebSocket 客户端/FastCGI multiplex、registry TLS/漏洞库、
覆盖率/mock/并行测试、UI 运行时（GUI 窗口后端）、JIT/增量、**LSP/DAP 与 IDE 调试器**、Windows 注册表、WASM 后端。
> 注：`zide`（官方 IDE，Win32 原生）已在 M3-70 交付，见 [`docs/ide.md`](docs/ide.md)；其断点调试/单步属 M4。

## 质量门禁（每次提交前全绿）

| 门禁 | 命令 | 当前结果 |
|---|---|---|
| 编译器 + IDE 单测 | `zig build test` | **1708 + IDE 103 = 1811**，exit 0（19 个 test binary；IDE 走 `ide/src/test_root.zig`） |
| IDE 冒烟（无窗口） | `bash tests/ide/smoke.sh` | 独立 `zide --selftest` 8/8 + 深浅主题 PNG 尺寸/魔数断言，exit 0 |
| 正向 e2e | `sh tests/run.sh` | **32/32**（stdout 逐字节比对） |
| 负向 e2e | `sh tests/run.sh` | **59/59**（exit 1 + 预期诊断码） |
| 专项 e2e | `tests/{http,observability,testing,stdlib_extra,fastcgi,otlp,registry,ws,net,http_ext,tools}/run.sh` | 40×3 / 18×3 / 11 / 41 / 10 / 13 / 26 / 13 / 19 / 3(42 断言) / 11 |
| 包管理 | `tests/pkg_run.sh`、`tests/registry/run.sh` | 14/14、26/26 |
| 格式化 | `bash tools/fmt_check.sh` | 262 文件 canonical + 幂等 + format→parse |
| 运行时自测 | `runtime/test_zrt*.c`（host+musl `-Werror`） | 并发 274 / HTTP 91 / net 47 / ws 54 / tcp 43 / legacy 533，0 failures |
| 代码体积 | `bash benchmarks/code_size/run.sh` | PASS（>5% REVIEW / >10% BLOCK，基线经评审） |
| 安全检查开销 | `bash benchmarks/safety/run.sh` | exit 0（方法学 v4；数据见 `docs/safety-checks.md` §12） |
| 文本搜索 | `bash benchmarks/text_search/run.sh` | exit 0（SIMD/naive/libc 三方一致） |
| HTTP 基准/探针 | `bash benchmarks/http/run.sh`、`client_many.py`、`run_c10k.sh` | keep-alive ~5.6k req/s；**C10K：10k 连接 ×4 req=40000 ok/0 fail，p99 39–46ms** |
| 文档一致性 | `bash tools/docs_check.sh` | 链接/数字/状态一致（CI 运行） |

## 仓库结构

```text
compiler/src/   token/ast/diag/types（冻结契约）+ lexer/parser/checker/codegen_c/pipeline/fmt/zui/pkg/main
runtime/        C99 运行时（分配/panic/字符串/并发/通道/HTTP/net/WS/FastCGI/TCP/可观测）+ 自测
std/            Z 标准库（核心/集合/网络/并发/可观测/测试/算法注册表）
tests/          正向 cases、负向 negative、各专项 e2e 与夹具
benchmarks/     text_search / code_size / safety / http
docs/ adr/ rfcs/  文档、架构决策、RFC（含实现记录）
examples/       示例程序；gui/ theme/ 为 §11 UI 预留
```

团队协作规则、诊断码约定、构建命令见 [`AGENTS.md`](AGENTS.md)；文档导航见 [`docs/INDEX.md`](docs/INDEX.md)。
