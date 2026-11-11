# RFC-0088: Windows 服务端（HTTP/1.1 + WebSocket）

- 状态：**已实现（M3-80，2026-11-11）**
- 关联规范：§7 运行时 ABI、§11 HTTP 运行时、§15.1 Windows
- 前置：RFC-0086（Windows 窗口）、RFC-0087（Windows 运行时补齐）

## 1. 问题

RFC-0087 把客户端能力（文件/线程/channel/TCP/CSPRNG）搬到了 Windows，但**服务端**仍缺失：
`tests/http/server_main.z`、`tests/ws/server_main.z` 交叉编译时报 20 个未定义符号
（`zrt_http_server_*`、`zrt_http_req_*`、`zrt_http_res_*`、`zrt_str_sub`）。

## 2. 实现（`runtime/zrt_win_http.c`，并入 `zrt_win.c` 同一翻译单元）

| 组件 | 实现 |
|---|---|
| 服务端生命周期 | `zrt_http_server_new`（`bind`/`listen`）、`_run`（accept 循环 + 每连接 `CreateThread`）、`_stop`（`shutdown` 唤醒 accept）、`_free`、`_bound_addr/_bound_port` |
| 请求解析 | 请求行（method/target/version）+ 头（最多 64）+ `Content-Length` 体（上限 4 MiB） |
| 请求访问器 | `method/path/query/version/header/body/body_ptr/ctx/set_ctx/take_conn` |
| 响应 API | `res_status/res_header/res_body/res_body_ptr/stream_begin|write|end/upgrade_ws` |
| 计数 | `requests/errors/accepted/closed/live_conns`（Interlocked） |
| WebSocket | `zrt_ws_accept_key`（**自带 SHA-1 + base64**）、`zrt_ws_send/recv/close`（RFC 6455 帧、掩码解码） |
| 其它 | `zrt_str_sub`（std.text 需要） |

并发模型：**线程/连接**。Windows 无 epoll；完整 IOCP 反应堆是独立工程，本轮不伪装成已实现。

## 3. 证据（`tests/winrt` → 6/6）

```
ok   all 59 corpus programs cross-compile to x86_64-windows-gnu
ok   GUI program imports USER32/GDI32 + CreateWindowExA
ok   TLS/HTTPS client imports WS2_32 (WinSock) + bcrypt (CSPRNG)
ok   linux e2e corpus still green (50/50)
ok   HTTP + WebSocket server programs cross-compile to x86_64-windows-gnu
ok   server imports WS2_32 winSock listen/accept
```

## 4. 限制（M4）

- 线程/连接模型：**不具备** POSIX 反应堆的 1 万连接目标；`ZRT_HTTP_REACTORS`/空闲超时等调参被忽略；
- HTTP 解析刻意做小：无 chunked、无 HTTP/2、无压缩；每响应 `Connection: close`；
- 未在真实 Windows 机器上运行验证（证据为交叉编译 + 导入表）；
- 编译仍经 `zig cc`（自举进度见 RFC-0085）。
