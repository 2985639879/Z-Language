# RFC-0034: HTTP gzip 请求/响应解码集成

- 状态：**已实现（M3-17，2026-11-08；仅解码）**
- 关联规范：§10.2（HTTP 语义/编码）、§15.2（HTTP 语义层）、§14.1（std.compress）
- 前置：RFC-0032（std.compress）、RFC-0011/0021（HTTP 服务端/客户端）

## 1. 服务端请求体解码（std/http.z）

- `HTTP_GZIP_MAX = 1 MiB`（默认解码上限，防炸弹）；`http_encoding_is_gzip(ce)` 大小写不敏感
  识别 `gzip`/`x-gzip`；`http_request_has_gzip(req)`。
- `http_gzip_decode_body(body, buf, cap) -> HttpGzipError!usize`；`http_decode_request_body(req, res,
  buf, cap)`：无 Content-Encoding → `error.not_encoded`（调用方继续 `req.body()`，行为不变）；
  gzip → 解压返回长度；坏数据 → **400** JSON `code:"bad_encoding"`；超 cap → **413**
  JSON `code:"payload_too_large"`；其他编码 → 400 bad_encoding。
- 证据：`./z test std/http.z` 6（+3：gzip 解码/坏数据/编码检测）；`tests/http_gzip` 覆盖
  `request_gzip_ok` / `bad_encoding_400` / 1.5MiB 炸弹 `bomb_413` / `no_encoding_ok`。

## 2. 客户端响应解码（std/http_client.z）

- `http_accept_encoding()` → `Accept-Encoding: gzip`；`http_request_gzip/http_get_gzip`（自动附加，
  2xx 校验，`error.invalid_status`）；`http_response_header`；`http_decode_response(resp,len,body,cap)`：
  `Content-Encoding: gzip` → 解压到调用方 body 缓冲并返回长度；否则原样拷贝（无 gzip 行为不变）；
  坏 gzip → bad_encoding；容量不足 → too_large。
- 证据：std/http_client 4（+2）；e2e Z 客户端 `/gzip`（gzip_len=21、gzip_body_ok=true）、
  `/plain`（plain_len=14）、404 → invalid_status。

## 3. e2e / 门禁

- `tests/http_gzip` **15/15**（python 压缩请求→回显/坏 gzip 400/炸弹 413/无编码；Z 客户端 gzip 响应
  解码/plain/404；3 次稳定）；`tests/http` 40×3 + coexist 不回归；`benchmarks/http/gate.py` PASS
  （p50 2.9ms / p95 7.4ms / p99 10.5ms）。
- `./z test std` 37；run.sh 32/32 + 59/59；fmt 203 文件；docs_check PASS；coverage gate PASS；
  code_size PASS；lint gate 43 文件 0 error/22 warning。

## 4. 限制（M4）

仅解码（无 gzip/deflate/br 编码）；请求体需 runtime 已缓冲完整压缩体（Content-Length 为压缩长度，
解码上限由调用方 cap 控制，默认 1MiB）；无流式/chunked gzip、无多 member；客户端需同时提供原始响应
缓冲与解码 body 缓冲；响应 chunked 仍不解码（既有 M2 限制）。
