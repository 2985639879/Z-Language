# RFC-0065: TLS 1.3 ALPN 协商（§18.2 / RFC 7301）

- 状态：**已实现（M3-50，2026-11-09）**
- 关联规范：§18.2（传输安全）、§10.2（HTTP 客户端 TLS/协议协商）
- 前置：RFC-0063（TLS 1.3 客户端握手）、RFC-0064（证书检查）

## 1. 实现

- **ClientHello**：新增 ALPN 扩展（`0x0010`，
  `application_layer_protocol_negotiation`），携带单个提案 `"http/1.1"`：
  `ext_data = ProtocolNameList(uint16 len ‖ (uint8 len ‖ name)*)`，
  即 `list_len = 9`、`ext_data_len = 11`。
- **EncryptedExtensions 解析**：`parse_alpn_from_ee()` 遍历 EE 的扩展，命中 `0x0010` 后取
  `ProtocolNameList` 中服务器选择的协议（最多 16 字节）。
- **Conn**：新增 `alpn[16] + alpn_len`，访问器 `client_alpn(c) -> str`（未协商返回空串）。
- 语义遵循 RFC 7301：客户端发的是**提案**，服务器可不选；服务器忽略扩展时握手照常完成、
  `alpn` 为空。

## 2. 证据（真实互操作）

`tests/tls13/run.sh` → **8/8**：
1. 构建客户端；
2. 3 次握手 + `HTTP/1.0 200 ok` + `cert_seen=1 cert_host=1 cert_time=1` + **`alpn=http/1.1`**
   （服务器 `openssl s_server -alpn http/1.1`）；
3. 3 次输出逐字节一致；
4. 证书主机名不匹配被识别（`cert_host=0`，非严格模式仍完成握手）；
5. **严格模式拒绝**该不匹配证书（exit 1、`fail=5`）；
6. 严格模式接受匹配证书；
7. **服务器不支持 ALPN** 时 `alpn=`（空）且握手/HTTP 仍成功（RFC 7301 提案语义）；
8. 非 TLS 端点握手失败（exit 1、`fail=2`）。

真实输出片段：
```
cipher=4865            # TLS_AES_128_GCM_SHA256
cert_seen=1
cert_host=1
cert_time=1
alpn=http/1.1
http_ok=HTTP/1.0 200 ok
```

## 3. 限制（M4）

- 客户端只提案 `http/1.1`（不支持 `h2` 协商；即使协商到 h2 也还没有 HTTP/2 over TLS 的集成，
  h2c 明文实现见 RFC-0046/0047）；
- 无服务端 ALPN 选择（无 TLS 服务端）；
- 仍**无证书签名校验**（RFC-0064 的已知限制照旧：主机名+有效期 ≠ 可信，不可用于生产）。

## 4. 门禁

- `zig build test` rc=0；run.sh **49/49 + 71/71**；`./z test std` 47；tests/tls13 **8/8**；
  fmt / docs / lint / coverage / code_size 全绿（数字见提交信息）。
