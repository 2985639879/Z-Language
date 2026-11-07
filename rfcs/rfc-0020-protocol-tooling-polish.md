# RFC-0020: 通用 TCP/FastCGI + 快照测试 + 注册表 yank + OTLP trace 导出

- 状态：**已实现（M2-26，2026-11-06）**
- 关联规范：§15.2（FastCGI 框架层）、§19.1.2（快照测试）、§13.3.4（yank/弃用）、
  §10.7.2/§10.7.3（OTLP 指标/trace）
- 前置：RFC-0011（HTTP）、RFC-0012（可观测性）、RFC-0013（测试框架）、RFC-0016（网络客户端）、
  RFC-0017（注册表）

## 1. 通用 TCP 服务端（runtime）

```c
int64_t zrt_tcp_listen(zstr host, uint16_t port);   /* port 0 → 临时端口；空 host=通配 */
int64_t zrt_tcp_accept(int64_t listen_fd);          /* 5s deadline → NetTimeout；scope cancel 可中断 */
int32_t zrt_tcp_listen_close(int64_t listen_fd);
int32_t zrt_tcp_listen_port(int64_t listen_fd);
```

- getaddrinfo(AF_UNSPEC, SOCK_STREAM, AI_PASSIVE) + SO_REUSEADDR + listen(128)；accepted conn 设
  5s 收发超时 + TCP_NODELAY；错误码 `NET_LISTEN=-4014`、`NET_TIMEOUT=-4015`；自测 **43/0**
  （listen(0)→connect→accept→双向 send/recv、超时、端口冲突、非法参数、scope cancel）。

## 2. FastCGI 响应端（std/fastcgi.z）

- FCGI 1.0 记录：8 字节头（version/type/requestId/contentLength/padding/reserved）+ content + padding；
- 响应端读 BEGIN_REQUEST(1)+PARAMS(4)+STDIN(5)，回 STDOUT(6)/STDERR(7)/END_REQUEST(3)；
- `fcgi_listen(host,port) -> Listener`、`Listener.accept() -> Conn`、`Conn.read_request() -> Request`
  （params/body≤1MiB/keep_conn）、`Request.param/body/method`、`Conn.write_stdout/stderr/write_end`、
  `FcgiError{protocol,too_large,io,closed,invalid,timeout}`；`fcgi_serve(listener, handler fn 指针)`。
- e2e `tests/fastcgi/run.sh` **10/10**（python raw-socket 客户端）：GET/POST echo、keep_conn 两次、
  大 body 拒绝、坏 version、STDIN 无 BEGIN 拒绝、SIGTERM；3 次一致。

## 3. 快照测试（std/test.z，§19.1.2）

- `test_snapshot(name, value)`：比较 `tests/snapshots/<name>.snap`；`Z_UPDATE_SNAPSHOTS=1` 写入；
  缺失/不匹配/非法 name（仅 `[A-Za-z0-9_.-]`，防穿越）→ 明确错误；`test_snapshot_i64` 便捷。
- `tests/testing/run.sh` 扩展 h–k：匹配通过、篡改失败、删除失败（提示 update env）、update 后通过；
  共 **11/11**。

## 4. 注册表 yank/deprecate（§13.3.4）

- 协议：`POST /packages/<n>/<v>/yank`（Bearer，`{"yanked":bool}`）、`POST .../deprecate`
  （`{"message":...}`）；`GET /index/<n>` 每版本 `{version, yanked?, deprecated?}`（旧字符串数组兼容）。
- 命令：`z pkg yank --registry --token <name>[@ver] [--undo]`、`z pkg deprecate ... --message`；
  add/update **永不选择 yanked**（精确命中 → 拒绝），deprecated 可用并在 list/audit 警告；
  cache meta 刷新；lock/SBOM 不记录 advisory（离线确定性/verify 稳定）。
- 单测 pkg.zig **28**；e2e `tests/registry/run.sh` **26/26**（yank 跳过/undo/deprecate 警告/401/404）。

## 5. OTLP trace 导出（§10.7.3）

- `std/trace.z`：64 条环形缓冲 span（name/start/end/request_id/status；满覆盖 + dropped；
  `trace_span_at/clear`；`trace_service_hash`/`trace_span_id`）。
- `std/otlp.z`：`otlp_build_traces`/`otlp_export_traces` → OTLP/HTTP JSON
  `resourceSpans→scopeSpans→spans`（traceId 32hex = request_id+service hash，spanId 16hex、kind=1、
  start/end UnixNano、status code 1/2、request_id attribute）POST `/v1/traces`；返回状态码。
- e2e `tests/otlp/run.sh` **13/13**（python stub 校验 JSON/路径/id 长度/status；真实 server 404 判定；
  3 次一致）。

## 限制（M3）

- TLS/https、HTTP/2、FastCGI multiplex/长连接池/异步、WebSocket 分片/deflate；
- 快照仅文件比较（无 diff 渲染/自动接受策略）；OTLP 无 protobuf/gRPC/父子 span/批量/重试/压缩；
- 注册表无 `--allow-yanked`/undeprecate；yank 仅影响新解析。
