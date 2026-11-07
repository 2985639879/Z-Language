# RFC-0021: UTF-8 最小支持（§14.2）+ C10K 并发探针（§10.2 缺口诚实测量）

- 状态：**已实现（M2-27，2026-11-06）**
- 关联规范：§14.2（文本编码/Unicode 边界）、§10.2（异步 I/O/并发模型）、§10.6（高并发门禁）
- 前置：RFC-0014（标准库）、RFC-0011（HTTP 服务端）

## 1. UTF-8 最小支持（std.text）

| API | 语义 |
|---|---|
| `text_utf8_validate(bytes) -> bool` | RFC 3629 严格校验：拒绝 overlong、surrogate U+D800..DFFF、>U+10FFFF、截断、非法/非最短编码 |
| `text_utf8_len(bytes) -> usize` | codepoint 数量；非法输入返回 0（文档明确） |
| `text_utf8_decode_at(bytes, off, *cp_out) -> usize` | 返回 1–4 字节长度；越界/非法 → 0（不写 out） |
| `text_utf8_encode(cp, buf, cap) -> usize` | 合法 cp 写 UTF-8；cap 不足/非法 cp → 0 |
| `text_utf8_next_boundary` / `text_utf8_prev_boundary` | 前进/后退一个 codepoint；非法处 ±1 退化，越界 clamp |
| `text_is_ascii` / `text_count_codepoint` | ASCII 检查 / 简单 codepoint 计数 |

- 自测 std/text.z 共 7 tests：边界 U+007F/0080/07FF/0800/FFFF/10000/10FFFF 往返、非法序列
  （`C0 80`、`ED A0 80`、`F5 …`、截断、lone continuation、坏 continuation）、len/boundary/ascii/count。
- e2e stdlib_extra 新增 7 项 UTF-8 断言（29/29，3 次稳定）。
- 限制（M3）：无 normalization（NFC/NFD）、大小写/Unicode 属性映射、分词、BOM。

## 2. C10K 并发探针（诚实测量，§10.2 未达成）

- `benchmarks/http/client_many.py`：python3 stdlib threads+sockets，启动 `tests/http/server_main.z`
  （默认 4 worker；`--workers 32` 临时替换源码副本），close/keepalive 两模式，1000 并发探针。
- 关键真实数据（loopback 单机）：
  - close 模式：1000 并发（1000 threads）1000/1000 成功，p50 1.52ms/p99 5.08ms；10000 总连接
    （1000 并发）10000/10000 成功、wall 2.745s；
  - keepalive：100 并发全成功；**500 并发 workers=4 失败 2310/5000（被拒/提前关闭），workers=32
    0 失败**；1000 连接批次 workers=4 失败 4180/10000、workers=32 仍失败 810/10000。
- 结论：**§10.2 C10K 未达成**——阻塞 pthread 工作池（4 worker + 队列 64）、keepalive 每连接绑定
  worker、无非阻塞/epoll/事件循环/背压；加线程不能解决结构性限制。M3 路径：epoll/kqueue 事件循环、
  每连接状态机、结构化并发/背压、可配置连接上限、真实 10k 客户端 + ulimit 调优、同机异步对比。
- results.md 新增「M2-27 C10K 探针（诚实，未达标）」小节；不设门禁、不伪造。

## 门禁

- `./z test std` 26 passed；`tests/run.sh` 29/29+51/51；stdlib_extra 29/29（3×）；fmt canonical；
  `benchmarks/http/run.sh` rc=0（run.py 重生成时保留 M2-27 小节）。
