# RFC-0026: §19.2 CI 门禁补齐（等价/双模式/算法注册表/Lint/高并发）+ edition + 多 reactor

- 状态：**已实现（M3-5，2026-11-08）**
- 关联规范：§19.2（CI 必须门禁 4/6/9/11/12）、§13.4（edition）、§10.4（限流/过载）、
  §10.6（高并发门禁）、§10.2（多 reactor）
- 前置：RFC-0013（测试框架）、RFC-0021（C10K 探针）、RFC-0023（epoll reactor）、RFC-0025（覆盖率）

## 1. CI 门禁

| 门禁 | 脚本 | 结果 |
|---|---|---|
| try 等价性（§19.2.6） | `tests/equiv/run.sh` | 5 对逐行 try vs 块级 try：生成 C 归一化后逐字节一致；白名单（#line/临时名前缀/纯作用域括号/no-op 收尾）显式文档化 |
| 双模式差分（§19.2.9） | `tests/dual/run.sh` | 5 程序（溢出/越界/除零/catch/泛型+dyn）ReleaseSafe vs ReleaseFast：stdout/退出码/panic 一致 |
| 算法注册表（§19.2.4） | `tools/check_algorithm_registry.sh` | registry.md 入口 24 ok / 0 missing；缺失 exit 1 |
| Lint 零错误（§19.2.1） | `tools/lint_gate.sh` | 41 文件 0 error / 15 warning（基线记录） |
| 高并发门禁（§10.6） | `benchmarks/http/gate.py` | keepalive 500 并发 workers=4：5 次校验 fail=0、timeout=0，3 次实测 p99 19.7/12.7/12.7ms（阈值 50ms）PASS |

## 2. edition（§13.4）

- `compiler/src/edition.zig`：`known = {"z2026","z2028"}`、`parse/name/describe`、
  `manifestEdition`、`findManifest`、`infer(alloc, start)`（最近 `z.pkg` 优先，缺省 z2026，
  未知 → error）、`inferWithSource`、`knownEditionsText/unknownEditionMessage/mismatchMessage`。
- CLI（Lead 接线）：`z build --edition z2026|z2028`（未知 → exit 2 + known 列表；
  与项目 edition 不一致 → warning，CLI 优先）；`z version` 动态显示项目 edition。
- 现状：z2026/z2028 语法/语义相同（M3 仅引入机制 + `z fix --edition` 最小迁移）；
  7 单测。

## 3. 限流/过载中间件（§10.4）

- `std.http_ext`：`ratelimit_apply(req,res,*TokenBucket,now)`（令牌不足 → 429 JSON
  `code=rate_limited` + `Retry-After: 1`；null 桶放行）、`concurrency_guard(res,in_flight,limit)`
  （超限 → 503 `overloaded`；limit=0 不限制）。
- `tests/ratelimit/` 10/10：突发 10 → 前 5 个 200、后 5 个 429（头/JSON 校验）；8 并发过载 →
  503 + 200 混合；3 次稳定。

## 4. 多 reactor（§10.2）

- `ZRT_HTTP_REACTORS`（1..8，默认 1，clamp）：reactor 0 在 run() 线程，其余独立线程（独立 epoll +
  wake eventfd + 连接列表）；**共享非阻塞 listener**（level-triggered；未选 SO_REUSEPORT，
  thundering-herd 在 loopback 实测无害）；**全局有界请求队列 + 共享 worker 池**
  （worker 经 owning reactor eventfd 唤醒响应）；优雅停止 join 全部 reactor+worker。
- additive stats：`accepted/closed/live_conns/reactor_count/queue_rejects`（relaxed 原子快照）。
- 自测 `test_zrt_http_multi.c` **65/0**（reactors=2/4 下 1000 并发 keep-alive 全 200、counters、
  3 轮 start/stop fd 无泄漏、单 reactor 不变、clamp 99→8/0→1/abc→1）。
- 基准（results.md「M3-5 multi-reactor」）：500×500 keepalive 1/2/4 reactors → 5000/0，
  p99 11.1/10.1/8.9ms；1000×1000 → 10000/0，p99 9.2/5.8/16.7ms（4 reactor 有噪声）；
  **不宣称线性扩展**（worker/同步 handler/客户端是瓶颈）。

## 5. 门禁与证据

- `zig build test`（见 README 计数）、`tests/run.sh` 29/29+52/52、专项 e2e 全绿
  （新增 ratelimit 10/10、equiv 5/5、dual 5/5）、fmt 180 文件、docs_check PASS、code_size PASS、
  runtime multi 65/0。

## 6. 限制

- try 等价性比较归一化 C（白名单屏蔽格式差异），不做运行时差分；双模式固定输入、无随机差分。
- edition 仅机制，无语义差异；`fix.zig` 维护独立 known 列表（需同步）。
- 限流为进程内（无分布式）；in-flight 为 check-then-increment 演示语义。
- 多 reactor：共享 listener thundering-herd、全局队列/worker 池、无 io_uring/TLS/HTTP2；
  基准单机非统计显著；一次并发构建负载下异常失败已记录且稳定后不可复现。
