# RFC-0011: HTTP/1.1 服务端 v1（标准库 + runtime，有界工作池）

- 状态：**已实现（M2-10，2026-11-06）**
- 关联规范：§15.2（HTTP 服务端：HTTP/1.1、FastCGI/WS 框架层、路由/中间件、WebSocket M3）、
  §11.2.1（HTML 渲染、XSS 转义、静态资源）、§10.2（禁止每连接一线程作为默认模型）、
  §10.4.4（超时/取消/优雅关闭）、§17.2（HTTP 语义验证）、§19.1（测试）
- 前置：RFC-0009/0010（scope/spawn/取消/通道/原子）、M2-9b 已实现

## 目标（M2-10 v1）

在 **runtime C + std/http.z** 上实现可用 HTTP/1.1 服务端：

1. **模型**：固定大小**有界工作池**（默认 4 worker，可配置）+ 有界连接/请求队列（背压），
   **不是每连接一线程**（§10.2）；accept 由 1 个线程负责，worker 从队列取连接处理；
2. **HTTP/1.1**：请求行/头部解析、`Content-Length` 与 `Transfer-Encoding: chunked` 请求体解码、
   keep-alive、`Host` 校验、请求行/头/体大小限制（超限 431/413）、`Connection: close`；
3. **响应**：状态码 + 头部 + body（`Content-Length`；未给出长度时 HTTP/1.1 用 chunked，
   HTTP/1.0 关闭连接）、自动 `Date`/`Server`、HEAD 不发送 body；
4. **路由/中间件（M2 最小）**：`std.http.Router` 支持静态路径 + `:param` 单段参数、
   method 匹配、404/405；中间件以**函数指针链**（`fn (&Request, &mut Response) -> bool`
   返回是否需要继续）实现（M2 不引入闭包）；
5. **超时/取消/关闭**：读超时（默认 5s）、keep-alive 空闲超时（30s）、`serve()` 在 scope
   取消时**优雅停止**（停止 accept → 排空队列 → join worker → 返回 `.cancelled`）；
   SIGINT/SIGTERM 设置停止标志（同一进程单/多 server 支持）；
6. **可观测（最小）**：请求计数/错误计数原子、可选 `--verbose` 日志由 std 打印（M3 结构化
   观测见 §10.7）。

**M2-10 不做**：WebSocket、HTTP/2、TLS、FastCGI（M3）、正式吞吐门禁（先出基准数据）、
每连接协程/异步 I/O 运行时（M3）。

## runtime C API（`runtime/zrt.h`）

```c
typedef int (*zrt_http_handler)(uint64_t req, uint64_t res, uint8_t* user);

uint64_t zrt_http_server_new(const char* addr, size_t addr_len, size_t workers, size_t queue_cap);
int  zrt_http_server_run(uint64_t srv, zrt_http_handler handler, uint8_t* user); /* blocks */
int  zrt_http_server_stop(uint64_t srv);    /* idempotent, graceful */
int  zrt_http_server_bound_addr(uint64_t srv, char* out, size_t cap); /* actual host:port */
void zrt_http_server_free(uint64_t srv);
uint64_t zrt_http_server_requests(uint64_t srv); /* 计数（最小可观测） */
uint64_t zrt_http_server_errors(uint64_t srv);

/* 请求访问器（返回 0=ok；指针/长度 out） */
int zrt_http_req_method(uint64_t req, const char** p, size_t* n);
int zrt_http_req_path(uint64_t req, const char** p, size_t* n);
int zrt_http_req_version(uint64_t req, int* minor);       /* 1 -> HTTP/1.1 */
int zrt_http_req_header(uint64_t req, const char* k, size_t kn, const char** p, size_t* n);
int zrt_http_req_body(uint64_t req, const uint8_t** p, size_t* n);

/* 响应设置（0=ok） */
int zrt_http_res_status(uint64_t res, int code);
int zrt_http_res_header(uint64_t res, const char* k, size_t kn, const char* v, size_t vn);
int zrt_http_res_body(uint64_t res, const uint8_t* b, size_t n);
```

- 地址字符串支持 `host:port`；`port=0` 时内核分配，用 `bound_addr` 查询（测试用）。
- 实现：socket/bind/listen、poll + accept、有界队列（mutex/condvar）、worker 线程
  （`pthread_create`，数量 = workers，1..=64）；每连接同步读写（阻塞 I/O + SO_RCVTIMEO），
  keep-alive 循环；队列满时返回 503 并 close（背压/过载保护）。
- 限制默认值：请求行 8 KiB、单头 8 KiB、头总 32 KiB、头数 100、body 1 MiB（超限 431/413）。
- 优雅停止：atomic stop flag；accept 线程以 100ms poll 超时检查；worker 处理完当前连接后退出；
  `run` 在 worker join 后返回。SIGINT/SIGTERM 以 sigaction 设置全局 stop（安装于首次 run）。
- 错误码沿用 `ZRT_ERR_CHAN_*` 风格新增 `ZRT_ERR_HTTP_*`（INVALID/ADDR/START/STOPPED）。

## std/http.z（Z，`#![unsafe]`）

```z
pub error HttpError { invalid, addr, start, stopped, too_large, timeout }

pub class Request { h: u64; pub fn method(&self) -> str; pub fn path(&self) -> str;
                    pub fn header(&self, name: str) -> ?str; pub fn body(&self) -> []u8; }
pub class Response { h: u64; pub fn status(&mut self, code: i32) -> void;
                     pub fn header(&mut self, k: str, v: str) -> void;
                     pub fn text(&mut self, body: str) -> void;
                     pub fn bytes(&mut self, body: []u8) -> void; }
pub fn serve(addr: str, workers: usize, handler: fn (&Request, &mut Response) -> void) -> HttpError!void;

pub class Router { ... }   // add(method, pattern, handler) / dispatch(&Request, &mut Response) -> bool
```

- `serve` 阻塞直到 scope 取消或 SIGINT/SIGTERM；`spawn serve(...)` 包裹可配合 scope。
- `Request.header("x")` 大小写不敏感；`path()` 返回 URL path（query 另行 `query()`，M2 可提供）。
- `Router`：固定容量路由表（默认 32 条，编译期/构造参数），静态匹配 + `:name` 单段参数
  （参数值通过 `Request.param(name)` 读取，M2 内部存于 Router 匹配上下文）。
- 中间件：`fn (&Request, &mut Response) -> bool` 数组（固定容量），false 短路。

## 测试与门禁

- runtime C 自测：socketpair/本机 loopback——连接拒绝、请求解析（GET/POST/keep-alive/chunked/
  超限 413/431/坏请求 400）、响应 chunked、优雅停止（停后端口释放）、并发 8 请求。
- e2e `tests/http/run.sh`（python3 客户端，CI 有）：
  1. 启动 `tests/http/server_main.z`（port 0，打印 `PORT=<n>` 到 stdout，测试读取）；
  2. GET /、GET /hello/:name（参数）、404、405、POST echo（Content-Length）；
  3. keep-alive：单连接两次请求（python http.client）；
  4. chunked 请求体（手动 socket 发送）；
  5. 并发 8 请求全 200（有界池）；
  6. 超限 body 1MiB+1 → 413；坏请求行 → 400/关闭；
  7. SIGTERM 优雅退出（进程 exit 0，端口释放）；`scope` 取消退出；
  8. 重复运行 3 次全部通过。
- 基准 `benchmarks/http/`（可选）：python 客户端 N=2000 请求（keep-alive）+ 并发 8，
  报告 req/s、p50/p99（honest，不设门禁；§15.2.4 目标待 M3 异步运行时）。
- CI：runtime 自测 + `tests/http/run.sh`（网络 loopback，Ubuntu 可用）。

## 风险与诚实边界

1. 阻塞 I/O + 线程池在 C10K/高并发下不达标（§10.2/§10.6 目标），v1 仅演示正确性与
   背压/超时/优雅关闭；异步运行时 M3。
2. TLS/HTTP2/WebSocket/FastCGI = M3；`Host` 校验仅基本。
3. 无外部依赖（不用 libmicrohttpd），全部 socket 系统调用 + 线程池自实现。
4. 每连接内存/缓冲区固定上限，超限返回 4xx，不 OOM。

---

## 实现记录（M2-10 落地）

- 运行时（zrt.c/h，+1.4k）：accept 线程 + 1..64 worker + 有界队列（满 503）、每连接 5s
  SO_RCVTIMEO、请求行/头/体限制（400/431/413/408）、Content-Length + chunked 解码、
  keep-alive（1.1 默认；1.0 显式；每连接 100 请求）、HEAD 无 body、自动 Date/Server、
  响应 CL 或 chunked、优雅 stop（SIGINT/SIGTERM/scope 取消）、requests/errors 计数；
  **TCP_NODELAY + 单次 sendmsg scatter/gather**（修复 Nagle 44ms→~160µs p50）；
  C 自测 **91 checks / 0 failures**（loopback 原始 socket：GET/HEAD/POST/chunked/keep-alive/
  400/431/413/404/500/query/并发8/优雅stop+端口重绑/scope cancel/keep-alive 延迟断言）。
- ABI（与 RFC 偏离仅类型形态，语义不变）：字符串统一 `zstr` 按值（`zrt_http_server_new(zstr...)`、
  `zrt_http_req_method/path -> zstr`、`zrt_http_req_header(req, zstr, zstr*)`、
  `zrt_http_res_header(zstr,zstr)`），`zrt_http_req_version -> 11/10`，补充
  `bound_port`/`req_query`/`body_ptr`/`res_body_ptr`/`req_ctx/set_ctx`；handler =
  `int (*)(u64 req, u64 res, uint8_t* user)`。
- 语言/编译器：函数指针间接调用与函数作值（codegen）、fn↔`*mut u8` unsafe cast（E0701 门禁）、
  `let _` 丢弃、void 绑定 E0202；E0607 放宽为错误集内唯一（std.http/std.channel 可共存）。
- std/http.z：Request/Response/Server、`serve(addr, workers, handler)`（用户 fn 经 `user` ctx
  桥接、固定顶层 bridge 还原）、Router（8 路由 + 4 中间件、静态 + 末尾 `:name`、404/405、
  参数经 request ctx）、std/io 增加 `eprintln/flush`。
- e2e `tests/http/run.sh`：**40 passed / 0 failed × 3 iterations + coexist**（13 项/轮 +
  HTTP+Channel 并存），wall 1.3–3.9s；SIGTERM/scope 取消优雅退出、端口释放验证。
- 基准 `benchmarks/http/`（N=1000 keep-alive，honest，不设门禁）：并发1 **5,601.5 req/s，
  p50 164µs，p99 404µs**（修复前 23.0 req/s / 44ms / 48ms，约 244×）；并发8 184.1 req/s
  （阻塞池 + 每连接绑定 worker，p99 39.6ms；归因 §10.2 异步运行时 M3）。
- 限制：阻塞 pthread 池（非 C10K/异步，§10.2/§10.6 目标 M3）；无 TLS/HTTP2/WebSocket/FastCGI；
  无流式 req/res（请求 ≤1MiB、响应 ≤8MiB）；keep-alive 空闲 5s（严于 RFC 30s）；Host 基础校验；
  Router 固定容量；无 HTML 模板/XSS 自动转义（§11.2 M3）。
