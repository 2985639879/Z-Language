# RFC-0018: WebSocket 服务端（RFC 6455 子集，§15.2）

- 状态：**已实现（M2-24，2026-11-06）**
- 关联规范：§15.2.2（WebSocket 框架层）、§15.2（HTTP 服务端生态）、§10.1（并发模型 v1）
- 前置：RFC-0011（HTTP 服务端）、RFC-0012（可观测性）、RFC-0016（网络客户端）

## 目标（M2-24 最小闭环）

在现有 runtime HTTP 服务端上提供**服务端 WebSocket**（RFC 6455 基本子集）：

1. **握手**：`Sec-WebSocket-Key` → `base64(SHA-1(key + GUID))`（runtime 自包含 SHA-1/base64）；
   101 Switching Protocols + handler 设置的 headers（含 Accept）；
2. **升级**：handler 内调用 `ws_upgrade(req, &mut res)` → runtime 写出 101、转移连接 fd
   （HTTP worker 此后不写普通响应、不 keep-alive、不 close）；
3. **帧**：服务端发送 unmasked+FIR（text/binary/ping/pong/close，≤1MiB）；接收强制客户端 mask，
   校验 RSV/FIN/opcode/长度；ping→pong、close echo、协议错误 close 1002、超长 1009；
4. **std API**：`ws_accept`、`ws_upgrade -> Conn`、`Conn.send_text/send_binary/send_ping/recv/close`、
   `WsMsg{opcode,len}`、`WsError{protocol,too_large,io,closed,invalid}`；
5. e2e：`tests/ws/`（python raw-socket 客户端：握手/Accept 校验、masked 文本/二进制 echo、
   ping→pong、close 1000、>1MiB 拒绝），3 次一致。

**不做（M3）**：客户端 WebSocket、分片/continuation 重组、permessage-deflate 扩展、TLS(wss)、
subprotocol 协商（仅 handler 自设 header）、多连接异步事件循环（当前每个连接在 handler 内阻塞）。

## runtime API

```c
zstr    zrt_ws_accept_key(zstr key);                 /* thread-local 28B 缓冲 */
int32_t zrt_http_res_upgrade_ws(uint64_t res);       /* 标记升级；要求 HTTP/1.1 + Key */
int64_t zrt_http_req_take_conn(uint64_t req);        /* 写 101 + headers，转移 fd；返回 fd */
int64_t zrt_ws_send(int64_t fd, int32_t opcode, uint8_t* payload, size_t len);
int64_t zrt_ws_recv(int64_t fd, uint8_t* buf, size_t cap, int32_t* opcode);
int32_t zrt_ws_close(int64_t fd, int32_t code);
```

- 错误码 `ZRT_ERR_WS_PROTOCOL=-4010`、`TOOBIG=-4011`、`IO=-4012`、`CLOSED=-4013`；
  帧上限 `ZRT_WS_MAX_PAYLOAD=1MiB`。
- take_conn 立即写 101（保证先于任何 WS 帧）；未 upgrade 就 take_conn → 错误（400）；
  只 upgrade 不 take_conn → handler 返回时补 101 并关闭（计 error）。
- fd 保留 HTTP 连接的 5s 收发超时 + TCP_NODELAY；所有权归 handler，需 close 一次。

## 测试与门禁

- runtime `test_zrt_ws.c` **45 checks / 0 failures**（host+musl）：RFC 6455 两组 SHA-1/accept 向量、
  101 握手、masked text/binary echo、ping→pong、close 1000、unmasked/FIN=0/>1MiB 拒绝、
  take_conn 错误路径、错误名；HTTP/concurrency/net/legacy 回归。
- e2e `tests/ws/run.sh` **11/11**（3 次输出一致）：handshake=101、Accept 校验、text/binary echo、
  ping→pong、close 1000、oversized rejected、SIGTERM rc=0。
- 回归：`./z test std` 25 passed、`tests/run.sh` 28/28+47/47、fmt canonical；CI loopback step。

## 限制

- 仅服务端；无分片重组、无扩展（deflate）、无 subprotocol 协商、无 TLS；
- 每连接在 handler 内阻塞 echo（v1 线程载体；异步事件循环 M3）；单消息 ≤1MiB；
- 收到 close 仅以 CLOSED 返回（框架回 echo，不改写 close code）。
