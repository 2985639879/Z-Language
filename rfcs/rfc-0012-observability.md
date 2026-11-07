# RFC-0012: 可观测性 v1 — 结构化日志 / 指标 / 追踪最小闭环（§10.7）

- 状态：**已实现（M2-11，2026-11-06）**
- 关联规范：§10.7.1（结构化日志：级别、字段、请求 ID）、§10.7.2（指标：counter/gauge/histogram、
  Prometheus 文本导出）、§10.7.3（追踪：trace/span、上下文传播）、§10.7.4（审计日志/脱敏）、
  §10.7.5（采样/动态级别）、§15.2（HTTP 集成）
- 前置：M2-10 HTTP/1.1；std.io 的 `eprintln/flush`；runtime MONOTONIC 时钟；无第三方依赖

## 目标（M2-11 最小闭环）

1. **结构化日志** `std.log`：级别（trace/debug/info/warn/error）、全局级别过滤（原子）、
   **logfmt** 单行输出到 stderr（`ts=<unix_ns> level=info msg="..." request_id=... key=value`）、
   固定字段数（无变参：`log_info(msg)`、`log_info_kv(msg,k,v)`、`log_info_req(msg, req_id)`）；
   审计日志 helper（`audit(msg)` 强制 error 级别、不可过滤）；
   脱敏：文档约定（不打印敏感字段，helper 提供 `redact` 布尔标志）。
2. **指标** `std.metrics`：固定容量注册表（默认 64 个名字槽，编译期常量），三类：
   `counter_add(name, v)`、`gauge_set(name, v)`、`histogram_observe(name, ns)`（分桶：固定 10 个
   指数桶）；渲染 Prometheus 文本（`# TYPE`/`# HELP` 省略 HELP，`name_total`/`name`/`name_bucket`+`+Inf`），
   写入 `str`（由调用方提供 8KiB 缓冲或 std 内部固定缓冲）。
3. **追踪** `std.trace`：请求 ID 生成（`trace.next_request_id()`：时间低位 + 原子计数，16 进制），
   span（`trace.begin("name") -> Span`、`span.end()` 记录 ns 到 histogram）；HTTP 集成 helper
   `trace.incoming(req)` 读 `x-request-id`（无则生成）并写入响应头（由 handler 使用）。
4. **HTTP 集成示例**：`tests/observability/server_main.z` 提供 `/metrics`（Prometheus 文本）、
   每请求 log 一行 + `x-request-id` 响应头；e2e 验证日志格式、/metrics 指标内容、request id 传播。
5. runtime 增补：`zrt_wall_clock_ns()`（UNIX 时间，日历日志用）、`zrt_random_u64()`（xorshift/PCG，
   采样/ID 用）；不改变现有 API。

**不做**：OTel SDK 完整实现、分布式追踪导出（OTLP/Jaeger）、日志轮转/文件 sink、动态采样率服务端
下发、审计合规存储（M3/M4）。

## 设计

- 无变参函数 → 固定 API 形态（`_kv`/`_req` 后缀）；不上动态分配：日志行用 512B 栈缓冲
  （std 无栈上动态缓冲？用 `[*]u8` + @alloc 或固定 array 字段）——M2 实现用 `@alloc` 256..1024B
  并 `defer @free`，或固定 `[512]u8` 数组（若语言支持局部数组）。
- 指标名字：固定 `[64][32]u8` 名字槽 + 原子值；未注册名字首次出现即注册（满则丢弃并计数溢出）。
- Prometheus 文本渲染到调用方提供的 `[]u8`（返回写入长度），HTTP handler 用固定缓冲
  `[8192]u8`；超限截断并注释。
- 全局级别/采样率用 runtime 原子（`zrt_atomic_i32`）或 std.sync AtomicI32。
- 日志字段值只支持 i64/u64/str/bool（helper 重载不同函数名）。

## 测试与门禁

- std 自测（`z test std`）：log 级别过滤/格式（stderr 捕获难，改为 `log.render_line` 纯函数单测）、
  metrics 计数/渲染文本、trace id 非空/唯一。
- e2e `tests/observability/run.sh`：启动 server（port 0），请求 5 次，断言：
  - `/metrics` 返回 `# TYPE`、counter/历史桶行、请求计数 ≥5、histogram `_count` ≥5；
  - 响应头有 `x-request-id`（两次请求不同）；日志 stderr 行含 `level=info`、`msg=`、
    `request_id=`、`path=`；
  - 无脱敏泄漏（示例不打印敏感字段）。
- 回归：`sh tests/run.sh` 不受影响（新用例放独立脚本/CI step）；fmt canonical。
- CI：`tests/observability/run.sh`。

## 限制（诚实）

- 无 OTel/OTLP 导出、无 span 嵌套/父子关系（v1 单 span）、无采样服务端控制、日志仅 stderr；
- metrics 固定容量、无标签（label）支持（M3 加 labels）；文本导出非完整 Prometheus 规范
  （无 HELP、histogram 桶命名遵循 `_bucket{le=...}` 基本形式）。

---

## 实现记录（M2-11 落地）

- runtime 增补：`zrt_wall_clock_ns()`（UNIX ns，非严格单调）、`zrt_random_u64()`
  （非密码学 xorshift64*，TLS 惰性播种、无锁）、`zrt_static_slot_get/set()`（16 个进程级
  原子槽，供 std 全局单例）、`zrt_str_make()`（非 owning zstr 视图）。C 自测 **246 checks / 0 failures**。
- std（顶层符号 `log_`/`metrics_`/`trace_`/`obs_rt` 前缀）：`std/log.z`（级别过滤、
  logfmt 渲染纯函数、info/kv/str/req_path、audit）、`std/metrics.z`（64 槽 counter/gauge/
  histogram + 8 指数桶 + Prometheus 文本渲染、进程级单例 + Mutex）、`std/trace.z`
  （request-id 生成/hex、x-request-id 解析、Span→histogram）、`std/obs_rt.z`（runtime extern 集中声明）。
- e2e `tests/observability/run.sh`：**18 passed / 0 failed × 3 iterations**（5×GET、x-request-id
  5/5 不同、传入 abc123 回显、/metrics TYPE/counter≥6/histogram buckets、stderr logfmt 行、
  SIGTERM rc=0）；metrics 片段 `# TYPE dur histogram`、`dur_bucket{le="5000"} 1`、`dur_count 1`。
- 限制：M2 语言限制导致 `log_render_line` 返回 `LogLine` 值类型、`trace_hex` 返回 `[16]u8`
  （配合 `zrt_str_make` 取 str 视图）；无 labels、无 OTLP/Jaeger、无日志文件 sink/轮转、
  无动态采样、日志字段为两行（M2 无多字段单行拼接）。
