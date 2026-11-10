# RFC-0081: TLS 连接收尾（close_notify）与连接 API 别名

- 状态：**已实现（M3-67，2026-11-09）**
- 关联规范：§18.2
- 前置：RFC-0063（客户端握手）、RFC-0060（ChaCha20）/0059（AES-GCM）记录层

## 1. 实现

`std/tls13_client.z`：

| 项 | 说明 |
|---|---|
| `client_close` | 关闭前发送 **close_notify**：`alert(level=warning(1), description=close_notify(0))`，用当前**写密钥**加密为 `inner type 21` 的应用数据记录；发送失败/分配失败时仍然完成 fd 关闭与内存释放（尽力而为、不影响清理） |
| `write(c, data, n)` / `read(c, out, cap)` / `close(c)` | 与 `client_write`/`client_read`/`client_close` 等价的短别名，便于把 TLS 连接当作普通连接使用 |

close_notify 的语义价值：对端（服务器）能区分「正常关闭」与「连接被截断」，避免把
truncation attack 之后的数据当成完整的响应结尾。

## 2. 证据

- `tests/tls13` → **24/24** 全部通过（含 3 次握手 + HTTP 200、P-384、RSA 全路径、多级链、
  ALPN、KeyUpdate、CRL、EKU、NameConstraints、非 TLS 端点拒绝）；
- 所有用例的客户端都会在读完响应后调用 `client_close`，即每条用例都在实际发送 close_notify
  之后正常退出（服务器端未报错、后续用例继续复用同一测试流程）；
- `./z test std` → **51** 模块；`run.sh` 49/49+71/71；fmt/lint/docs 全绿。

## 3. 限制

- 不等待对端回送 close_notify（单向通知后立即关闭 fd）；
- 不实现半关闭/双工关闭序列、不实现 `user_canceled` alert、不实现重协商/KeyUpdate 后的关闭时序
  压力测试；
- 仍无 TLS 服务端、会话票据/0-RTT、h2-over-TLS。
