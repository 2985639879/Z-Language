# RFC-0047: HTTP/2 HPACK Huffman/动态表 + CONTINUATION + 流控

- 状态：**已实现（M3-30，2026-11-08）**
- 关联规范：§15.2（HTTP/2 语义）、§10.2（HTTP 并发）
- 前置：RFC-0046（h2c 最小子集）

## 1. HPACK 解码完整化

- **Huffman 解码**：RFC 7541 Appendix B 全 257 码表；逐位匹配、EOS/非法 padding 检测；
  RFC C.4.1 向量 `"www.example.com"` → `f1e3c2e5f23a6ba0ab90f4ff`（单测通过）。
- **动态表**（每连接）：incremental indexing（0x40 添加）、never indexed（0x10 不添加）、
  动态索引（1..61 静态、62+ 动态、1=最新）、evict（max 4096、oldest 淘汰、条目>max 清表）、
  size update（0x20；>initial_max → protocol error）；解码完整。
- 编码仍只使用静态表/字面量（合法但较大；Huffman/动态表编码 M4，文档化）。
- 字符串复制到调用方 scratch，header 视图不依赖帧缓冲生命周期。

## 2. CONTINUATION / PADDED / PRIORITY

- 服务端：HEADERS 无 END_HEADERS → 暂存并读 CONTINUATION（同 stream 校验、header block ≤64KiB）；
  PADDED（pad 长度+尾部 padding）、PRIORITY（5B 前缀）解析；HEADERS while pending → protocol。
- 客户端：响应 HEADERS 无 END_HEADERS 时自行拼接 CONTINUATION；支持 PADDED/PRIORITY 前缀。

## 3. 流控

- 新增 `H2Window`（avail/initial，consume/add/set_initial 按 delta 调整）+ 单测。
- 服务端：连接/流发送窗口（默认 65535）、处理 SETTINGS INITIAL_WINDOW_SIZE（同步在用流窗口）、
  响应 DATA 发送前等待 WINDOW_UPDATE（等待期处理 SETTINGS/PING/WINDOW_UPDATE，其它帧 unsupported）、
  每 DATA 后连接/流 WINDOW_UPDATE、接收端窗口记账校验（超限 → GOAWAY FLOW_CONTROL_ERROR）。
- 客户端：解析 INITIAL_WINDOW_SIZE、DATA 后发送正确 4B WINDOW_UPDATE（流+连接）；发送侧窗口等待为
  简化版（小 body 场景，文档化）。

## 4. 证据

- std/http2 单测 **17**（+8：Huffman 向量/字面量/padding 错误、动态表添加+索引/淘汰/size update、
  CONTINUATION 拼接、PADDED+PRIORITY、窗口记账）；tests/http2 **17/17 ×3**：
  python raw 客户端 → Z 服务端（Huffman 请求头、动态表第一请求 indexing→第二请求索引 62、
  HEADERS+CONTINUATION 分片、PADDED|PRIORITY、INITIAL_WINDOW_SIZE=0 → HEADERS 后 DATA 阻塞、
  WINDOW_UPDATE 后收 body、3 流乱序 5→3→1、POST 回显、404）；python server（Huffman 响应头）↔
  Z 客户端 status 200/body 正确；`./z test std` 40。
- 限制（M4）：HPACK 编码无 Huffman/动态表条目；SETTINGS_HEADER_TABLE_SIZE 不调整解码 max（固定 4096）；
  客户端发送侧窗口简化/接收记账不严格；等待窗口期间非控制帧 unsupported（无排队）；无 TLS/ALPN、
  PRIORITY 语义、服务端推送、trailers；CONTINUATION ≤64KiB；单连接串行 accept。

## 5. 门禁

- `zig build test` rc=0（1637）；run.sh **37/37 + 63/63**；专项 e2e 全绿（http2 17/17、security 12、
  stdlib_extra 93、repl 4、profile 4、pkg 17、otlp 22×3、observability 18×3、http 40×3 等）；
  fmt **219 文件**；docs_check PASS；coverage gate PASS；code_size PASS；
  lint gate 46 文件 0 error/23 warning。
