# RFC-0016: 网络客户端 v1（TCP / HTTP 客户端 / OTLP 指标导出）

- 状态：**已实现（M2-21，2026-11-06）**
- 关联规范：§10.7.2（指标导出/OTLP）、§15.2（HTTP 生态，客户端方向）、§13.3（注册表客户端的基础）、
  §10.4.4（超时/错误可观测）、§14.1（标准库：网络）
- 前置：RFC-0011（HTTP 服务端）、RFC-0012（可观测性/指标）

## 目标（M2-21 最小闭环）

1. **runtime TCP 客户端**：`zrt_net_connect/send/recv/close/set_timeout`（fd 句柄、5s 超时、
   getaddrinfo 解析、负错误码），供 std 与未来 TLS/注册表客户端复用；
2. **`std/net.z`**：`TcpStream` 包装（connect/send/recv/close/set_timeout）+ `NetError`；
3. **`std/http_client.z`**：最小 HTTP/1.1 客户端（GET/POST、原始响应字节、状态码/body 解析），
   阻塞读、`Connection: close`；
4. **`std/otlp.z`**：OTLP/HTTP JSON 指标导出（counter sum + histogram → `/v1/metrics` POST），
   返回 HTTP 状态码，`otlp_export_ok` 判 2xx；**无网络时错误明确、不静默**；
5. e2e `tests/net/`（loopback）：客户端对本地 HTTP server 的 GET/POST/404、OTLP 假端口错误路径、
   OTLP 真实 server 404 状态判定、3 次输出一致。

**M2-21 不做（M3/M4）**：TLS（https）、HTTP/2、WebSocket 客户端、chunked 响应解码、重定向/代理/
连接池/DNS 缓存、OTLP protobuf/gRPC、重试/批量/压缩、异步 I/O。

## runtime C API（`runtime/zrt.h`）

```c
int64_t zrt_net_connect(zstr host, uint16_t port);           /* fd>=0 或负错误码 */
int64_t zrt_net_send(int64_t fd, uint8_t* buf, size_t len);  /* send-all，成功返回 len */
int64_t zrt_net_recv(int64_t fd, uint8_t* buf, size_t cap);  /* 单次 recv，0=EOF */
int32_t zrt_net_close(int64_t fd);
int32_t zrt_net_set_timeout(int64_t fd, int32_t ms);         /* 0=禁用，负=INVALID */
```

- connect：`getaddrinfo(AF_UNSPEC, SOCK_STREAM)` + 非阻塞 connect + `poll` 5s deadline；成功后恢复
  阻塞模式 + `SO_RCVTIMEO/SO_SNDTIMEO=5s` + `TCP_NODELAY`。
- 错误码：`ZRT_ERR_NET_RESOLVE=-4006`、`CONNECT=-4007`、`IO=-4008`、`INVALID=-4009`；
  `zrt_error_name` 映射 `NetResolve/NetConnect/NetIo/NetInvalid`。
- send 为 send-all（EINTR 重试、MSG_NOSIGNAL）；recv 单次返回（超时归 IO）；close 单次关闭
  （关闭后不得再用）。DNS 解析不受 5s connect deadline 约束（系统 resolver）。

## 标准库

```z
import std.net;
import std.http_client;
import std.otlp;

var s = net_connect("127.0.0.1", 8080) catch { ... };
_ = s.send(bytes) catch { ... };
let n = s.recv(buf, 4096) catch { ... };   // 0 = EOF
s.close();

var resp: [8192]u8 = undefined;
let n2 = http_get("127.0.0.1", 8080, "/", &resp[0], 8192) catch { ... };

let status = otlp_export_metrics("127.0.0.1", 4318, "z-svc", &mut m, &json[0], 8192) catch { ... };
if (otlp_export_ok(status)) { ... }
```

- `TcpStream{fd:i64}`：send/recv/set_timeout/close；`NetError{resolve,connect,io,timeout,invalid}`
  映射 runtime 错误码（runtime 目前把超时归 IO，timeout 变体预留）。
- `http_request` 组装 HTTP/1.1（`Host`、`Content-Length`、`Connection: close`），响应原始字节写入
  调用方缓冲（不分配）；`http_parse_status`/`http_find_body` 辅助；请求上限 8192。
- `otlp_export_metrics`：从 `Metrics` 渲染文本构造 OTLP/HTTP JSON（resource `service.name`、
  scope `z.std.metrics`、counter `sum` + histogram `bucketCounts/explicitBounds/count/sum`），
  POST `/v1/metrics` 返回状态码；gauge 暂不导出（M3）。

## 测试与门禁

- runtime `test_zrt_net.c` **47 checks / 0 failures**（host + musl 静态）：loopback echo 往返、
  64KiB send-all、连接拒绝→CONNECT、无效 host→RESOLVE、EOF→recv 0、set_timeout 200ms→IO、
  默认 5s 超时、错误名、非法 fd/port；host 连跑 3 次稳定。
- `tests/net/run.sh` **19/19**（loopback，3 次逐字节一致）：HTTP client GET 200/body、POST echo、
  404；OTLP 假端口明确错误；OTLP 对真实 server `/v1/metrics` 404 状态判定；server SIGTERM rc=0。
- 回归：`./z test std` 24 passed；`sh tests/run.sh` 28/27→28+47；fmt canonical；code_size PASS；
  其它 benchmark 不受影响。
- CI：runtime net 自测 + `bash tests/net/run.sh`（loopback）。

## 限制

- 无 TLS（仅 http://）；无 DNS 缓存/连接池/代理；阻塞 I/O 无 event-loop（异步 M3）。
- HTTP 客户端：无 chunked 请求、无重定向、响应 chunked 不解码（原样返回）。
- OTLP：HTTP/JSON 子集（无 protobuf/gRPC、重试、批量、压缩），gauge 不导出；
  失败路径明确（状态码/网络错误），不静默。
- 每个 connect 重新解析 DNS；connect 黑洞地址超时路径已实现但 CI 无确定性计时用例。
