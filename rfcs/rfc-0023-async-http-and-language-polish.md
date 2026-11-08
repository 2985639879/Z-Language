# RFC-0023: epoll HTTP reactor（C10K 路径）+ 裸指针/Send-Sync + 限流/连接池/Secrets + §18 Lint

- 状态：**已实现（M3-2，2026-11-08）**
- 关联规范：§10.2（异步 I/O/事件循环）、§10.4（背压/限流）、§10.5（连接路径）、
  §4.1.4（裸指针）、§4.3.4（Send/Sync）、§18（安全编码：注入/密钥/Secrets）、§19.2 门禁
- 前置：RFC-0009/0010（并发/通道）、RFC-0011（HTTP 服务端）、RFC-0022（M3-1 标准库）

## 1. epoll HTTP reactor（runtime，ABI 不变）

- `zrt_http_server_run()` 所在线程为 **reactor**：非阻塞 listener + 连接入 epoll
  （`EPOLLIN|EPOLLONESHOT|EPOLLRDHUP`），per-connection 请求状态机
  （REQ_LINE→HEADERS→BODY/CHUNK_*→TRAILERS，沿用 8K 行/8K 单头/32K 头/100 头/1MiB body）。
- 完整请求 → **有界请求队列**（容量 clamp(queue_cap×8,512,4096)，满 503；超 4096 连接 503）
  → worker 线程池（workers 1..64，默认 4）调用**现有同步 handler** → 响应单次 sendmsg
  （临时阻塞 + SO_SNDTIMEO 5s）→ keep-alive 回 reactor（不绑定 worker）。
- idle 5s 关闭；半请求 stall 5s → 408；eventfd 唤醒优雅停止；SIGINT/SIGTERM/scope 取消语义不变；
  WebSocket 升级路径（take_conn）兼容（EPOLL_CTL_DEL + 恢复阻塞）。
- 旧阻塞实现保留：`-DZRT_HTTP_LEGACY` 或 `ZRT_HTTP_LEGACY=1`，epoll 失败自动回退。
- **验证**：`test_zrt_http_epoll.c` 36/0（1000 并发 keep-alive ×2 轮 workers=4 全 200；
  200 idle 连接不占 worker；700 burst + 慢 handler → 503 背压；413 限制；graceful stop；legacy）；
  `tests/http` e2e 40×3 绿；C10K 探针（benchmarks/http/results.md「M3-2 epoll reactor」）：
  keepalive 500/1000 并发 × workers 4/32 全部 0 fail（M2-27 时 2310/4180/810 失败），
  p99 8.6–24.9ms。**仍不宣称 10k 同时存活 socket 达成**（客户端/资源限制）。

## 2. 语言补全（checker）

- **裸指针隐式转换（§4.1.4）**：`&T`→`*T`、`&mut T`→`*mut T`（unsafe 门禁，E0701）；
  `&mut T`→`*T`、`*mut T`→`*T` 允许；`*T`→`*mut T`/`*T`→`&T` 拒绝（E0202）；
  写只读 `*T` → E0202（"read-only raw pointer … use *mut T"）。
- **Send/Sync 最小检查（§4.3.4，E0702）**：`spawn`/`detach` 实参必须 Send：
  允许标量/str/func/`?T`/错误联合/数组/全 Send 聚合/不可变 `&T`/`Channel<T>` 句柄；
  拒绝 `&mut T`、裸指针、slice、`dyn`、其它 class 值（明确消息给替代方案）。
  保守结构近似：无 shared/引用计数/跨线程借用生命周期分析。
- 测试：checker 322（+11：裸指针 5 + Send 6）。

## 3. 标准库（§10.4/§18）

| 模块 | 内容 |
|---|---|
| `std.ratelimit` | `TokenBucket`（容量/补充/饱和/时钟回退保护）、`SlidingWindow`（16 槽窗口）、单线程文档 |
| `std.pool` | `FixedPool`（调用方数组、零堆分配、get/put/in_use/avail） |
| `std.audit` | `mask_secret`（前2+***+后2，<8 全 *）、`audit_redact_key`（password/token/secret/key/authorization 大小写不敏感） |

## 4. §18 Lint（z lint）

- `compiler/src/lint_rules.zig`（纯行级、无分配）：L0007 硬编码密钥、L0008 路径遍历风险、
  L0009 SQL 字符串拼接；`check_line/check_source` + `Sink` 回调。
- `pipeline.lint`：规则在**类型检查之前**对源文件运行（未通过 z check 的 WIP 文件也能 lint）；
  类型检查失败时输出 `lint: N warning(s) (source rules only; type check failed — run z check)`。
- 测试：lint_rules 8 单测；`tests/lint/run.sh` 7/7（三规则触发、干净文件无误报、既有 example）。

## 5. 门禁与证据

- `zig build test` rc=0（**1331**）；`tests/run.sh` 29/29+51/51；专项 e2e 全绿（含 http 40×3、
  stdlib_extra 46、http_ext 3/3、tools 11/11、lint 7/7）；fmt **150 文件**；
  code_size PASS；runtime epoll 36/0、http 91/0、ws 54/0。
- 安全基准 §8.4：M3-2 codegen 局部固定数组直出后重测（结果与归因见
  `docs/safety-checks.md` §14；测量需静默机器，CPU 竞争会放大数值）。

## 6. 限制

- 单 reactor 线程 + 同步 handler + 固定 worker 池；worker 写响应为阻塞 send（慢客户端最多占 5s）；
  无 io_uring/多 reactor/TLS/HTTP2；10k 同时存活 socket 未验证。
- Send/Sync 为保守近似；rate limit 单线程/无持久化；FixedPool 线性扫描；Secrets 仅子串匹配；
  Lint 非 AST 级（误报可能）；codegen 数组直出仅安全子集（逃逸即包装）。
