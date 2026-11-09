# RFC-0046: HTTP/2 明文（h2c）最小服务端 + 客户端

- 状态：**已实现（M3-29，2026-11-08；最小可运行子集：帧/HPACK 静态+字面量/多流/单流客户端）**
- 关联规范：§15.2（HTTP/2 语义）、§10.2（HTTP 服务端并发）
- 前置：RFC-0011（HTTP/1.1）、RFC-0023（epoll HTTP）、RFC-0021/0026（客户端）

## 1. 实现（std/http2.z，约 1500 行）

- **帧层**（RFC 7540 §4/6）：9B 头（len24/type/flags/stream_id）编解码；SETTINGS 空帧+ACK、
  HEADERS（END_HEADERS/END_STREAM）、DATA（END_STREAM）、WINDOW_UPDATE（发送）、PING/ACK、
  RST_STREAM、GOAWAY；帧长 ≤16384、stream-id 校验、未知帧忽略。
- **HPACK 子集**（RFC 7541）：完整 61 条静态表 + 字面量（无索引 / never indexed）、整数/字符串编解码；
  请求编码（`:method`/`:scheme` 静态索引 + `:path`/`:authority`/content-length 字面量）、响应编码
  （`:status`/content-type/content-length）。**动态表/表大小更新 → `dynamic_table_unsupported`，
  Huffman 位 → `huffman_unsupported`**（文档化）。
- **服务端**：`http2_serve_conn(fd, handler)` / `http2_serve(listener, handler)`（前知识 h2c，校验
  24B 前言）：单连接 ≤16 并发流，HEADERS/DATA 按流累积，请求完成（END_STREAM）即调用 handler，
  **响应按完成顺序乱序写出**；请求体 ≤1MiB（超限 RST_STREAM）、每个 DATA 回 WINDOW_UPDATE
  （流+连接）；响应 HEADERS + DATA 分块（≤16384，末块 END_STREAM）；空响应 body 在 HEADERS 带
  END_STREAM。
- **客户端**：`h2c_connect(host, port)`（前言 + SETTINGS，读取服务器 SETTINGS 并 ACK，处理 PING）+
  `h2c_request(client, method, path, body, resp_buf, cap) -> usize`（单流 sid=1，GET/POST 等，
  `:status` 存 `H2Client.status`，body 写调用方缓冲）+ `h2c_close`（GOAWAY+关闭）。
- 证据：Z 单测 **9**（静态表/整数/请求往返/字面量/Huffman 拒绝/动态表拒绝/帧头往返+短帧/SETTINGS/
  WINDOW_UPDATE/响应编解码）；e2e `tests/http2` **12/12 ×3**：python raw h2c 客户端 → Z 服务端
  交错 3 流（stream 1 GET、stream 3 POST 回显、stream 5 404）且**响应乱序 5→3→1**；Z 客户端 →
  python raw h2c 服务端（status 200、body "hello from py h2"）；`./z test std` **40**。

## 2. 未实现/明确报错（M4）

CONTINUATION/HEADERS 分片 → `continuation_unsupported`；Huffman 编解码 → `huffman_unsupported`；
动态表/表大小更新 → `dynamic_table_unsupported`；HEADERS PADDED/PRIORITY → `unsupported`；
完整流控未实现（响应不等待 WINDOW_UPDATE、未处理 SETTINGS INITIAL_WINDOW_SIZE/窗口记账）；
无 TLS/ALPN（仅 h2c 明文前知识）、无 h2c Upgrade、无 PRIORITY 语义/服务端推送/trailers；
客户端单流 sid=1、`:authority` 固定 "localhost"、一次一个请求；服务端 handler 完成顺序响应
（非主动多路并发执行）。

## 3. 门禁

- `zig build test` rc=0；run.sh **37/37 + 63/63**；专项 e2e 全绿（http2 12/12、security 12、repl 4、
  profile 4、pkg 17、otlp 22×3、observability 18×3、http 40×3 等）；fmt **218 文件**；
  docs_check PASS；coverage gate PASS；code_size PASS；lint gate 45 文件 0 error/22 warning。
