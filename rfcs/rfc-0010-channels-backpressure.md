# RFC-0010: 有界通道、多路等待与背压（`Channel<T>` / `select2`）

- 状态：**已实现（M2-9b，2026-11-06）**
- 关联规范：§10.1.3（通道：有界、关闭语义、`select` 确定语义、消息传递优先）、
  §10.4（有界队列、背压传导、限流、超时/取消/优雅关闭、过载可观测）、§10.6（高并发门禁雏形）
- 前置：RFC-0009（scope/spawn/取消/原子/互斥运行时，已实现）

## 目标（M2-9b 最小闭环）

1. **有界 `Channel<T>`**（标准库，泛型聚合）：`channel_new<T>(cap)`、`send/recv`（阻塞）、
   `try_send/try_recv`（非阻塞，`.would_block`）、`close`、`len/capacity`、`free`；
2. **关闭语义**（§10.1.3.2）：关闭后 `send` 返回 `.closed`；`recv` 排空缓冲区后返回 `.closed`；
3. **多路等待**：`select2_recv(a, b)`（阻塞，返回选中的通道索引）——采用**显式优先级**
   （先 a 后 b），语义确定、可测试（§10.1.3.3 允许"随机公平或显式优先级"二选一）；
4. **背压**：有界通道满时 `send` 阻塞（生产者被下游减速），`try_send` 返回 `.would_block`；
   容量非法 → `.invalid`；过载时拒绝次数可观测（返回错误可计数）；
5. **取消响应**：阻塞的 `send/recv/select2` 在 scope 取消时返回 `.cancelled`（运行时用
   10ms 定时等待轮询取消标志，取消延迟 ≤10ms，文档标注）；
6. 运行时提供 `zrt_now_ns()`（单调时钟）与 `zrt_sleep_ns()`，供超时/限流测试使用。

**M2-9b 不做**：`select` 专用语法（用 std 函数）、无界通道（禁止默认）、通道内元素的
自动 Drop、动态类型、async I/O 通道；高并发 QPS 门禁仍待 HTTP/异步运行时（M3）。

## 运行时 C API（`runtime/zrt.h`）

```c
uint64_t zrt_chan_new(size_t elem_size, size_t cap);   /* 0 = failure */
void     zrt_chan_free(uint64_t ch);
int      zrt_chan_send(uint64_t ch, const void* elem); /* 0 ok; CLOSED/CANCELLED */
int      zrt_chan_recv(uint64_t ch, void* out);        /* 0 ok; CLOSED when drained */
int      zrt_chan_try_send(uint64_t ch, const void* elem); /* WOULD_BLOCK */
int      zrt_chan_try_recv(uint64_t ch, void* out);
void     zrt_chan_close(uint64_t ch);
size_t   zrt_chan_len(uint64_t ch);
size_t   zrt_chan_capacity(uint64_t ch);
int      zrt_chan_select2(uint64_t a, uint64_t b);     /* 0=a, 1=b（a 优先）; CLOSED/CANCELLED */
uint64_t zrt_now_ns(void);                              /* monotonic */
void     zrt_sleep_ns(uint64_t ns);
```

- 实现：pthread mutex + condvar（not_empty/not_full）+ 环形缓冲区（elem_size 字节/元素，
  malloc/free 由 runtime 负责）；关闭时 broadcast 两个 condvar。
- 错误码：`ZRT_ERR_CHAN_CLOSED / WOULD_BLOCK / INVALID`（与既有 CANCELLED 同区间）。
- 所有阻塞等待使用 `pthread_cond_timedwait`（10ms 片）并检查 `zrt_check_cancelled()`。
- `select2`：先查 a，再查 b（a 优先），两者都不可用则等待；关闭/取消返回错误码。

## 标准库（`std/channel.z`，`#![unsafe]`）

```z
pub error ChannelError { closed, cancelled, would_block, invalid }

pub class Channel<T> {
    handle: u64
    cap: usize

    pub fn send(self: &Channel<T>, v: T) -> ChannelError!void;
    pub fn recv(self: &Channel<T>) -> ChannelError!T;
    pub fn try_send(self: &Channel<T>, v: T) -> ChannelError!void;
    pub fn try_recv(self: &Channel<T>) -> ChannelError!T;
    pub fn close(self: &Channel<T>) -> void;
    pub fn len(self: &Channel<T>) -> usize;
    pub fn capacity(self: &Channel<T>) -> usize;
    pub fn free(self: &mut Channel<T>) -> void;
}

pub fn channel_new<T>(cap: usize) -> ChannelError!Channel<T>;
pub fn select2_recv<T>(a: &Channel<T>, b: &Channel<T>) -> ChannelError!u32; // 0=a,1=b
```

- 元素传递：`send` 把值 memcpy 进通道（非 Copy 值在调用点被移动）；`recv` 返回新值，
  接收方获得所有权；通道本身不做元素 Drop（调用方负责）。
- 临时缓冲：`@alloc(@sizeOf(T))` + `@free`，指针转换在 `unsafe` 内（语言要求，E0701）。
- **限制**：`T` 应避免同时含堆所有权且被双方重复释放的用法；文档标注 M3 提供显式
  `Owned<T>` 消息类型。

## 诊断（编译期）

无新语法 → 无新诊断码；编译期错误沿用既有（未处理 `!T` → E0601 等）。运行时错误为
`ChannelError`。

## 测试与门禁

- runtime C 自测扩展：单/多生产者消费者（FIFO 正确性）、关闭语义（send 失败/recv 排空）、
  try 满/空、select2 优先级、取消响应（scope cancel 后 ≤10ms）、now_ns 单调、容量非法。
- e2e `tests/cases/channels.z`（确定性）：
  1. cap=2，spawn 生产者 send 0..2、消费者 recv 0..2（背压阻塞隐式验证），输出 sum=3；
  2. `try_send` 满 → `.would_block` 计数；`recv` 后成功；
  3. `close` 后 send → `.closed`；recv 排空后 `.closed`；
  4. `select2_recv`：填两个通道，验证**a 优先**；a 空 b 满 → 选 b；
  5. 取消：消费者阻塞在空通道，scope body 返回错误 → 消费者 `.cancelled`，join 后确定输出。
- 负向：无需新诊断；`tests/cases/channels.z` 重复 3 次 sha256 一致。
- 基准：`benchmarks/concurrency/`（可选）：通道吞吐（1/2/4 生产者）×小/大容量，报告
  msg/s 与背压行为；数据入库但不设阈值（高并发门禁 M3）。
- CI：runtime 自测 + `tests/run.sh`。

## 限制与后续

| 项 | 状态 |
|---|---|
| 有界通道/关闭/try/select2/取消响应/背压 | ✅ M2-9b |
| `select` 专用语法、动态通道集合 | ⛔ M3 |
| 无界通道 | ⛔ 规范禁止默认 |
| 通道元素自动 Drop/所有权消息类型 | ⛔ M3 |
| 异步 I/O 通道与线程池运行时、QPS/P99 高并发门禁 | ⛔ M3（§10.2/§10.6） |
| 限流（令牌桶） | 可选（M2-9b 时间允许则提供 `std/ratelimit.z`） |

---

## 实现记录（M2-9b 落地）

- runtime（zrt.c/h，+313）：有界环形缓冲 + mutex + not_empty/not_full condvar；阻塞等待 10ms
  `pthread_cond_timedwait` 片并轮询取消；关闭先排空再 CLOSED、close 幂等并 broadcast；
  `zrt_chan_select2` 显式 a 优先、数据优先于关闭；MONOTONIC `zrt_now_ns`/`zrt_sleep_ns`；
  错误码 `ZRT_ERR_CHAN_CLOSED/WOULD_BLOCK/CHAN_INVALID`。C 自测 **220 checks / 0 failures**
  （新增 97 项通道/时钟检查；取消延迟实测 0.17–0.28ms，最坏 1 个 10ms 片）。
- std/channel.z（`#![unsafe]`）：泛型 `Channel<T>`（send/recv/try_*/close/len/capacity/free）、
  `channel_new<T>`、`select2_recv<T>`、`ChannelError`；@alloc/@sizeOf 临时缓冲 + unsafe 指针读写在
  runtime 与 Z 之间零拷贝传递元素。
- checker 支撑：`*p = v` 写穿（deref lvalue，unsafe 门禁）、pointer→raw cast 统一 E0701 门禁、
  跨模块泛型聚合方法体延迟检查（修真实 bug）、`let _` 丢弃绑定、let 初始化器嵌套借用语句级、
  `&Channel<T>` 泛型实参推断。
- codegen：验证无缺口（泛型聚合/extern/@alloc/指针 cast/`*p`/`!Channel<T>`/scope+spawn 全部现成）；
  新增 2 个回归测试。
- e2e `tests/cases/channels.z`：背压（cap=2 生产者/消费者）、try 满/空、close 语义、select2
  优先级（双满→0、a 空 b 满→1）、取消（`.cancelled`）、E0607 共存（std.concurrency + std.channel）；
  输出 16 行确定性，**连续 3 次 sha256 一致**（`09b63cce…`）。
- **E0607 裁决**：保持 M2-1 错误变体名全局唯一（不改 C ABI）；`std.concurrency.check_cancelled`
  改用推断错误集复用 `.cancelled`，`std.channel.ChannelError` 是唯一声明处。
- 限制：无 select 语法/动态通道集合/无界通道（M3）、通道不做元素 Drop、free 单所有者、
  取消 ≤10ms 协作式。
