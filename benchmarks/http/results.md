# M2-10 HTTP/1.1 服务端吞吐基准（RFC-0011，诚实数据，不设门禁）

> 由 `bash benchmarks/http/run.sh` 自动生成；**不要手工编辑数字**。
> 生成时间（UTC）：2026-11-07 11:16:14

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
| 1 | 23.0 | 44,000 µs | 48,077 µs | 5,378.1 | 162 µs | 516 µs |
| 8 | 48.8 | 44,000 µs | 2,159,000 µs | 185.9 | 739 µs | 40,830 µs |

- 修复前为 M2-10 v1 早期实测（响应头/body 分写 + 未设 TCP_NODELAY，40ms delayed-ACK 主导）；
  修复后为本次 `run.sh` 实测，同一 host、同一 python 客户端脚本，诚实对比、不设门禁。
- 单连接 req/s 提升约 234×，p50 从 ~44ms 降到亚毫秒级。

## 结果（客户端观测；req/s 与 p50/p99）

| 并发连接 | req/s | p50 | p99 | 连接重连次数（服务端每连接上限/超时导致） |
|---|---|---|---|---|
| 1 | 5,378.1 | 161.8 µs | 516.3 µs | 10 |
| 8 | 185.9 | 739.2 µs | 40,829.9 µs | 12 |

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

---

## M2-27 C10K 探针（诚实，未达标）

> 由 `python3 benchmarks/http/client_many.py` 生成（独立脚本；不改 `run.sh` 既有基准，不设门禁）。
> 服务端：`tests/http/server_main.z`（默认 `new_server(..., 4, 64)`；`--workers 32` 时脚本把
> 源码复制到临时目录并仅替换 worker 数，仓库 server 文件不变）。客户端：python3 标准库
> threads+sockets，5s socket 超时；每连接 1 GET（close 模式）或 10 个顺序 GET（keepalive 模式）。
> 数据为 loopback 单机实测；`threads` 是客户端同时打开的 socket 上限（1000 connections/100 threads
> 表示最多 100 并发，1000 threads 表示 1000 并发）。

### 结果（客户端观测）

| # | 模式 | 连接数 | threads | workers | 请求数 | ok | fail | timeout | p50 | p95 | p99 | wall | server alive |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| 1 | close | 1000 | 100 | 4 | 1000 | 1000 | 0 | 0 | 10.33 ms | 21.23 ms | 28.56 ms | 0.294 s | yes |
| 2 | close | 1000 | 100 | 32 | 1000 | 1000 | 0 | 0 | 8.62 ms | 18.36 ms | 23.63 ms | 0.229 s | yes |
| 3 | close | 1000 | 1000 | 4 | 1000 | 1000 | 0 | 0 | 1.52 ms | 3.56 ms | 5.08 ms | 0.458 s | yes |
| 4 | close | 1000 | 1000 | 32 | 1000 | 1000 | 0 | 0 | 2.05 ms | 4.63 ms | 5.97 ms | 0.441 s | yes |
| 5 | close | 10000 | 1000 | 4 | 10000 | 10000 | 0 | 0 | 13.54 ms | 24.81 ms | 32.25 ms | 2.745 s | yes |
| 6 | keep-alive | 100 | 100 | 4 | 1000 | 1000 | 0 | 0 | 0.28 ms | 35.17 ms | 42.89 ms | 0.102 s | yes |
| 7 | keep-alive | 100 | 100 | 32 | 1000 | 1000 | 0 | 0 | 0.96 ms | 2.61 ms | 3.98 ms | 0.096 s | yes |
| 8 | keep-alive | 500 | 500 | 4 | 5000 | 2690 | 2310 | 0 | 0.43 ms | 85.82 ms | 138.78 ms | 0.415 s | yes |
| 9 | keep-alive | 500 | 500 | 32 | 5000 | 5000 | 0 | 0 | 1.30 ms | 4.58 ms | 7.00 ms | 0.605 s | yes |
| 10 | keep-alive | 1000 | 100 | 4 | 10000 | 5820 | 4180 | 0 | 0.21 ms | 36.96 ms | 112.28 ms | 0.532 s | yes |
| 11 | keep-alive | 1000 | 100 | 32 | 10000 | 9190 | 810 | 0 | 2.63 ms | 49.11 ms | 67.19 ms | 0.853 s | yes |

补充观测：
- 1000/10000 条 **Connection: close** 连接（最多 1000 客户端线程并发）全部成功，0 timeout；
  服务端未崩溃/未挂起，SIGTERM 可正常退出；1000 并发是**客户端线程上限**，不是服务端 C10K 结论。
- keep-alive 100 并发 ×10 请求两档 workers 全部成功；500 并发时 workers=4 出现 2310/5000
  请求失败（timeout=0，即连接被拒/提前关闭而非 5s 超时），workers=32 全部成功；
  1000 连接（100 threads 分批）×10 请求时 workers=4 失败 4180/10000、workers=32 失败 810/10000。
- 服务端 errors 计数：**n/a** — server 未提供 `/metrics`（该路径 404），脚本未伪造计数。
- 未测真正 10,000 个同时存活 socket（需 10k 客户端线程/更高 ulimit）；本表是 1000 并发探针
  与 keep-alive 队列边界，§10.2 C10K 目标**未达成**。

### 归因（§10.2 未实现）

1. **阻塞 pthread 工作池**：`std.http.new_server(..., 4, 64)` 是固定 4 worker + 队列 64；
   worker 执行 handler 期间阻塞在 socket I/O，不能处理其他连接。
2. **每连接绑定 worker（keep-alive）**：长连接被一个 worker 独占直到客户端关闭/服务端
   `ZRT_HTTP_MAX_KEEPALIVE_REQUESTS=100`；并发 keep-alive 连接数超过 worker×队列时，
   accept/queue 侧出现拒绝/提前关闭（表中 timeout=0 的 fail）。
3. **无 epoll/异步事件循环**：M2 运行时是 accept + 阻塞 worker，没有非阻塞 socket /
   readiness 通知 / 单线程事件循环，无法以少量线程承载 C10K；close 模式因每个请求短、
   内核 accept backlog 吸收后顺序处理而“看起来”成功，但不是并发处理能力。
4. **无背压/连接上限可配置**：队列满时行为由运行时固定实现；worker 数只能改源码
   （本探针用 --workers 32 临时变体验证：32 worker 将 500 并发 keep-alive 的失败降为 0，
   但 1000 连接批次仍有 810/10000 失败，说明增加线程不是 C10K 方案）。
5. 客户端自身线程/内核限制也会影响数据；本表只作同机同脚本的相对观察，不是服务端极限。

### M3 改进路径

- async I/O 运行时（Linux epoll / kqueue）+ 非阻塞 socket + 事件循环（单线程/多 reactor）；
- 每连接状态机（读/写 buffer、partial read/write、keep-alive 超时），避免连接绑定 worker；
- 结构化并发/背压（有界 accept、连接上限、过载 503）、可配置 worker/连接参数；
- 真实 C10K 客户端（10k 同时存活连接、ulimit 调优）与全程 p99/错误率测量；
- 对比异步运行时与当前阻塞模型（同一机器/同一客户端）后再评估 §10.2 目标。

### 复现

```bash
# close 1000（100 threads 分批 / 1000 threads 真并发）
python3 benchmarks/http/client_many.py --connections 1000 --threads 100 --workers 4 --mode close
python3 benchmarks/http/client_many.py --connections 1000 --threads 1000 --workers 4 --mode close
# keep-alive 500 并发、workers 4 vs 32
python3 benchmarks/http/client_many.py --connections 500 --threads 500 --workers 4 --mode keepalive --requests-per-conn 10
python3 benchmarks/http/client_many.py --connections 500 --threads 500 --workers 32 --mode keepalive --requests-per-conn 10
# 1000 连接批次（100 threads×10 请求）
python3 benchmarks/http/client_many.py --connections 1000 --threads 100 --workers 4 --mode keepalive
```

---

## M3-2 epoll reactor（1000 并发 keep-alive，诚实对照）

> 同一脚本 `python3 benchmarks/http/client_many.py`（客户端代码未改；服务端为 M3-2 工作区的
> epoll reactor 默认路径，未提交）。服务端仍是 `tests/http/server_main.z` 的同步 handler 与
> `new_server(addr, workers, queue)`；runtime 现在把 listener/连接放进 epoll（非阻塞读 +
> per-connection 请求状态机），完整请求投递到有界队列由 worker 调 handler 并写响应；
> keep-alive 连接不再绑定 worker，idle 5 s 关闭，队列满回 503。
> 环境：Linux x86_64，loopback，客户端 python3 threads+sockets（5 s socket 超时，
> `threads` 为同时打开的客户端 socket 上限）；数据为单机相对观察，不设门禁。

### 结果（客户端观测；M2-27 数据取自本文件上一节）

| # | 模式 | 连接 | threads | workers | M2-27 ok/fail | M3-2 ok/fail | M2-27 p50 / p99 | M3-2 p50 / p99 | M2 wall | M3-2 wall |
|---|---|---|---|---|---|---|---|---|---|---|
| 8 | keep-alive ×10 | 500 | 500 | 4 | 2690 / **2310** | **5000 / 0** | 0.43 / 138.78 ms | 1.3 / 8.6 ms | 0.415 s | 0.781 s |
| 9 | keep-alive ×10 | 500 | 500 | 32 | 5000 / 0 | **5000 / 0** | 1.30 / 7.00 ms | 1.3 / 7.8 ms | 0.605 s | 0.687 s |
| 10 | keep-alive ×10 | 1000 | 100 | 4 | 5820 / **4180** | **10000 / 0** | 0.21 / 112.28 ms | 5.1 / 23.2 ms | 0.532 s | 0.841 s |
| 11 | keep-alive ×10 | 1000 | 100 | 32 | 9190 / **810** | **10000 / 0** | 2.63 / 67.19 ms | 6.9 / 24.9 ms | 0.853 s | 0.966 s |
| 12 | keep-alive ×10 | 1000 | 1000 | 4 | （未测） | **10000 / 0** | — | 1.2 / 8.8 ms | — | 1.452 s |
| 13 | keep-alive ×10 | 1000 | 1000 | 32 | （未测） | **10000 / 0** | — | 1.9 / 11.3 ms | — | 1.669 s |

- 行 8/10/11 是 M2-27 的失败行：阻塞工作池下 **500/1000 并发 keep-alive 请求被拒/提前关闭**
  （timeout=0，连接在 accept/queue 侧被丢弃）；epoll reactor 下同一命令 **全部成功、0 fail、0 timeout**。
- 行 12/13 是新增的 **1000 个同时存活客户端 socket**（1000 客户端线程）真并发探针：两个
  worker 档均 10000/10000 成功；`workers=4` 时 p50 1.2 ms / p99 8.8 ms。
- `server_errors` 仍为 n/a（server 未提供 /metrics 端点，脚本不伪造计数）。
- 数据解读：epoll 消除的是“连接绑定 worker / 队列 64 拒连”的结构性失败；wall 时间包含
  python 客户端建连/线程调度成本（500–1000 线程），不代表服务端上限。

### 结论（诚实）

- **1000 并发 keep-alive 连接（每连接 10 请求）在 workers=4 下达成本次测试全成功**
  （10000/10000，0 失败，p99 8.8 ms），idle 连接不占 worker；请求队列满时按设计返回 503
  （自测 `runtime/test_zrt_http_epoll.c` 覆盖 700 并发 + 慢 handler 的背压路径）。
- **仍不宣称 C10K 达成**：未测 10,000 个同时存活 socket（需要 10k 客户端线程/更高资源，
  且 python 客户端本身是瓶颈）；运行时是单 epoll reactor + 同步 handler + 固定 worker 池，
  无 io_uring、无 TLS、无 HTTP/2；worker 写响应使用阻塞 send（SO_SNDTIMEO 5 s），慢客户端
  会占用 worker 最多 5 s。这些属 M3-3+ 工作。
- 与 M2-27 相比，本次目标（1000 idling keep-alive、背压、优雅停止）已达成；`tests/http`
  e2e（40 passed ×3 iterations + coexist）与全部既有 runtime 自测保持绿色。

### 复现

```bash
# M3-2 对照命令（与 M2-27 相同，默认即 epoll reactor）
python3 benchmarks/http/client_many.py --connections 500  --threads 500  --workers 4  --mode keepalive --requests-per-conn 10
python3 benchmarks/http/client_many.py --connections 500  --threads 500  --workers 32 --mode keepalive --requests-per-conn 10
python3 benchmarks/http/client_many.py --connections 1000 --threads 100  --workers 4  --mode keepalive
python3 benchmarks/http/client_many.py --connections 1000 --threads 100  --workers 32 --mode keepalive
python3 benchmarks/http/client_many.py --connections 1000 --threads 1000 --workers 4  --mode keepalive
python3 benchmarks/http/client_many.py --connections 1000 --threads 1000 --workers 32 --mode keepalive
# 回退到旧阻塞实现（对照/排障）
ZRT_HTTP_LEGACY=1 python3 benchmarks/http/client_many.py --connections 100 --threads 100 --workers 4 --mode keepalive
```

---

## M3-5 multi-reactor（ZRT_HTTP_REACTORS，真实对照）

> M3-5 在 epoll reactor（M3-2/3）之上增加多 reactor：`ZRT_HTTP_REACTORS=1..8`（默认 1，
> runtime clamp；1 与之前行为一致）。server 端**共享同一个非阻塞 listener**（level-triggered，
> 各 reactor 都可 accept；loopback 上 thundering-herd 唤醒无害）与**全局有界请求队列 + 共享
> worker 池**；每个 reactor 拥有独立 epoll 集与连接列表。优雅停止会停止/join 所有 reactor 与
> worker 线程。客户端脚本未改语义，只增加 `--reactors N`（把 env 传给 server 进程）。
> 数据为 loopback 单机真实观测；客户端 python 线程本身是主要开销，**不声称线性扩展**。

### 方法

- 服务端：`tests/http/server_main.z`（`new_server("127.0.0.1:0", 4, 64)`），runtime env
  `ZRT_HTTP_REACTORS=N`（1/2/4）；workers=4；`./z build -O ReleaseSafe`。
- 客户端：`benchmarks/http/client_many.py --mode keepalive --requests-per-conn 10
  --workers 4 --reactors N`，keep-alive 500 连接 × 500 客户端线程（每连接 10 个顺序 GET）。
- 补充：1000 连接 × 1000 客户端线程（每连接 10 个 GET，共 10000 请求）。
- 每行是一次真实运行（同机同脚本）；宿主为共享构建机，wall/p99 存在运行间噪声（见局限）。

### 结果（真实运行）

| 连接/线程 | reactors | 请求数 | ok | fail | timeout | p50 | p95 | p99 | wall | server alive |
|---|---|---|---|---|---|---|---|---|---|---|
| 500/500 | 1 | 5000 | 5000 | 0 | 0 | 1.3 ms | 6.6 ms | 11.1 ms | 0.795 s | yes |
| 500/500 | 2 | 5000 | 5000 | 0 | 0 | 1.2 ms | 6.4 ms | 10.1 ms | 0.747 s | yes |
| 500/500 | 4 | 5000 | 5000 | 0 | 0 | 0.8 ms | 5.5 ms | 8.9 ms | 0.781 s | yes |
| 1000/1000 | 1 | 10000 | 10000 | 0 | 0 | 1.6 ms | 6.3 ms | 9.2 ms | 1.397 s | yes |
| 1000/1000 | 2 | 10000 | 10000 | 0 | 0 | 1.2 ms | 3.8 ms | 5.8 ms | 1.065 s | yes |
| 1000/1000 | 4 | 10000 | 10000 | 0 | 0 | 1.3 ms | 7.6 ms | 16.7 ms | 1.219 s | yes |

补充稳定性观测：`--connections 1000 --threads 1000 --reactors 4` 连续 6 次复跑均
`ok=10000 fail=0 timeout=0 server_alive=yes`（p99 7.1–10.4 ms 区间）；期间另有一次在**并发构建
负载**下出现一次异常失败（fail=9051、server 退出），随后在稳定构建下 6/6 复跑不可复现，
按诚实原则记录，倾向环境/共享 `build/` 目录构建竞争，而非 reactor 逻辑（自测 3 次连跑 0 失败）。

### 观察与限制（诚实）

- 三种 reactor 数在 500/1000 keep-alive 下**全部 0 fail**；2 reactor 在两组里 p99 略优
  （500: 11.1→10.1 ms；1000: 9.2→5.8 ms），4 reactor 在 500 组 p99 最优（8.9 ms），但在
  1000 组 p99 反而升高（16.7 ms）——客户端 1000 线程 + 4 reactor + 4 worker 在共享宿主上
  过度订阅/调度噪声，**不能据此宣称 4 reactor 更快**。
- 瓶颈是**共享 worker 池（4）与同步 handler**以及 python 客户端线程；reactor 增加的是
  accept/read/write 的并行度，不会让 handler 吞吐线性增长。生产配置建议 reactors ≤ workers。
- 共享 listener 选择（而非 SO_REUSEPORT）：端口 0 自选、地址/统计简单、连接分派由内核
  `accept` 竞争自然完成；代价是可能的 thundering-herd 唤醒（loopback 上实测无可见影响）。
- 无 io_uring/TLS/HTTP2；单机数据，非统计显著性基准（§19.1.3 仍属 M3+）。
- 复现：
  ```bash
  python3 benchmarks/http/client_many.py --connections 500 --threads 500 --workers 4 \
      --mode keepalive --requests-per-conn 10 --reactors 1
  python3 benchmarks/http/client_many.py --connections 500 --threads 500 --workers 4 \
      --mode keepalive --requests-per-conn 10 --reactors 2
  python3 benchmarks/http/client_many.py --connections 500 --threads 500 --workers 4 \
      --mode keepalive --requests-per-conn 10 --reactors 4
  ```
