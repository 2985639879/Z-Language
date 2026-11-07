# M2-10 HTTP/1.1 服务端吞吐基准（RFC-0011，诚实数据，不设门禁）

> 由 `bash benchmarks/http/run.sh` 自动生成；**不要手工编辑数字**。
> 生成时间（UTC）：2026-11-07 04:17:34

## 环境与命令

| 项 | 值 |
|---|---|
| Z 工具链 | `z 0.1.0 (edition z2026, toolchain Zig 0.14.1)` |
| 服务端 | `tests/http/server_main.z`（有界工作池 4 worker；阻塞 I/O；keep-alive） |
| 客户端 | python3 `http.client`，keep-alive，请求 `/hello/bench`（Router 参数路由） |
| 每个场景请求数 | 1000（并发 1 / 并发 8 各 8 线程内 125 次） |
| 复现 | `bash benchmarks/http/run.sh`（可加 `--requests N`） |

## 修复前后对比（runtime：TCP_NODELAY + 单次 sendmsg；同 host/同客户端）

| 并发连接 | 修复前 req/s | 修复前 p50 | 修复前 p99 | 修复后 req/s | 修复后 p50 | 修复后 p99 |
|---|---|---|---|---|---|---|
| 1 | 23.0 | 44,000 µs | 48,077 µs | 5,601.5 | 164 µs | 404 µs |
| 8 | 48.8 | 44,000 µs | 2,159,000 µs | 184.1 | 681 µs | 39,645 µs |

- 修复前为 M2-10 v1 早期实测（响应头/body 分写 + 未设 TCP_NODELAY，40ms delayed-ACK 主导）；
  修复后为本次 `run.sh` 实测，同一 host、同一 python 客户端脚本，诚实对比、不设门禁。
- 单连接 req/s 提升约 244×，p50 从 ~44ms 降到亚毫秒级。

## 结果（客户端观测；req/s 与 p50/p99）

| 并发连接 | req/s | p50 | p99 | 连接重连次数（服务端每连接上限/超时导致） |
|---|---|---|---|---|
| 1 | 5,601.5 | 163.6 µs | 403.5 µs | 10 |
| 8 | 184.1 | 681.0 µs | 39,644.9 µs | 12 |

- 总请求数约 2000（含两次场景各 warmup 少量请求未计入）。
- 服务端为 M2-10 阻塞 pthread 工作池（非 §10.2 目标异步运行时），本表仅用于正确性/规模
  证据与回归对比，**不作为性能门禁**（§15.2.4 / §10.6 高并发目标属 M3）。

## 已知限制

- 服务端自 M2-10-fix 起对 accepted socket 设 `TCP_NODELAY` 并用单次 `sendmsg` 写
  header+body（runtime 修复前 p50 ≈ 44ms，为 Nagle + delayed ACK 的 40ms 延迟；修复后本表
  为亚毫秒~几十 µs 级）。
- keep-alive 单连接每 100 请求被服务端关闭（`ZRT_HTTP_MAX_KEEPALIVE_REQUESTS=100` 既定行为），
  故 1000 请求场景出现约 10 次重连；重连次数已在表中列出。
- 并发 8 的聚合 req/s 可能低于并发 1：M2-10 是**阻塞 pthread 工作池 + 每连接绑定 worker**，
  4 个 keep-alive 长连接会占住 4 个 worker，其余连接在队列等待（p99 体现为排队），
  这正是 §10.2 要求 M3 异步运行时替换的原因；本表不作极限吞吐解释。
- python 客户端本身是单线程 `http.client`（并发场景每线程一个连接），客户端开销会限制
  req/s 上限；测量目的是相同时刻场景对比，不是服务端极限。
- 仅 loopback；未测 TLS/HTTP2/WebSocket（M3）。
- 服务端每连接阻塞 I/O（读超时 5s、keep-alive 空闲 30s），高并发/C10K 不达标属预期。
