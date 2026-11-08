# RFC-0033: WebSocket 客户端 + 覆盖率阈值门禁

- 状态：**已实现（M3-16，2026-11-08）**
- 关联规范：§15.2（HTTP/WS 语义，客户端形态）、§19.2（覆盖率门禁）、§10.7
- 前置：RFC-0024（WS 服务端）、RFC-0020（网络客户端）、RFC-0027（行覆盖率）

## 1. WebSocket 客户端（std/ws.z）

- `ws_connect(host, port, path) -> WsError!WsClient`：`std.net.net_connect`（5s 超时）+ HTTP/1.1 Upgrade；
  随机 16B `Sec-WebSocket-Key`（CSPRNG + base64）、完整请求头；读取响应并校验 **101** 与
  `Sec-WebSocket-Accept = base64(SHA1(key + RFC6455 GUID))`（纯 Z：crypto_sha1 + base64）；
  失败 `error.bad_handshake`。
- 帧：`ws_send_text/binary/ping/close(code,reason)`——客户端**强制掩码**（4B 随机 mask、126/127
  扩展长度、分块发送）；`ws_recv(buf,cap) -> WsError!WsFrame{opcode,len,fin}`——拒绝 masked 服务器帧、
  `fin=0` → `fragmented_unsupported`、`len>cap` → `too_large`、ping 自动回 pong、pong 忽略、
  close 回显并返回 opcode=8。
- 纯函数可测：`ws_client_accept_key`、`ws_parse_header`、`ws_build_client_frame`。
- 证据：自测 **7**（RFC6455 accept 向量 `dGhlIHNhbXBsZSBub25jZQ==` → `s3pPLMBiTxaQ9kYGzzhZRbK+xOo=`、
  掩码往返、四类帧构造、服务器帧解析/扩展长度/masked 拒绝、分片检测、坏握手）；
  `tests/ws_client/` **8/8**（python echo 服务端 + Z 客户端 hello/binary/ping/close，3 次稳定）；
  `./z test std` 37；`tests/ws` 13/13 服务端不回归。
- 限制（M4）：无 TLS/wss、无分片重组/扩展（permessage-deflate）/代理/重定向；握手响应 4KiB
  单次读取（服务端在响应头后提前发帧会被忽略）；accept key 堆视图小泄漏。

## 2. 覆盖率阈值门禁（§19.2）

- `z coverage report [--out FILE] [--summary] [--min-lines PCT] [--min-functions PCT] [PATH...]`
  （兼容 `--min-lines=60`）：打印 `coverage gate: lines 81.8% (18/22) min 60.0% PASS|FAIL`；
  低于阈值 exit 1、达到/相等 exit 0、无数据/非法阈值 exit 2。
- `tools/coverage_gate.sh [--min-lines PCT] [--min-functions PCT]`（默认 60/60）：构建
  `tests/coverage/cov_prog.z --coverage` → 运行 → 过滤 `std/`、`runtime/` 记录（项目源覆盖率）→
  report 阈值判定；真实 PASS：functions **71.4% (5/7)**、lines **81.8% (18/22)**；
  `--min-lines 90 --min-functions 80` → FAIL exit1。
- 证据：coverage.zig **12**（+4：parsePercent 合法/非法、低于阈值 exit1、达到 exit0、无数据 exit2）；
  `tests/coverage/run.sh` 13/13。
- 限制：仅行/函数阈值（无分支阈值）；行覆盖为 @L 行级（无行记录时回退函数声明行近似）；
  gate 排除 std/runtime 为项目约定，全量可直接 `z coverage report`。

## 3. 门禁

- `zig build test` rc=0（1534）；run.sh **32/32 + 59/59**；专项 e2e 全绿（新增 ws_client 8/8、
  coverage gate PASS）；fmt **202 文件**；docs_check PASS；code_size PASS；lint gate 43 文件
  0 error/21 warning；algorithm registry 24/24。
