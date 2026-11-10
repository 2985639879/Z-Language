# RFC-0075: TLS 1.3 KeyUpdate 收发（§4.6.3 / §7.2）

- 状态：**已实现（M3-60，2026-11-09）**
- 关联规范：§18.2
- 前置：RFC-0062（KeyUpdate 原语 `tls13_update_traffic_secret`）、RFC-0063（客户端握手）

## 1. 实现

`std/tls13_client.z`：

| 能力 | 说明 |
|---|---|
| `Conn.wsecret` / `Conn.rsecret` | 保存应用流量密钥（此前只存 key/iv，无法前进一代） |
| `advance_write_keys` / `advance_read_keys` | 用 `tls13_update_traffic_secret` 前进一代并重置序号 |
| `client_key_update(c, request_update)` | 发送 KeyUpdate 并立即前进**发送**密钥 |
| `client_read` 中的接收处理 | 应用数据阶段收到 inner type 22 且消息类型 24 → 前进**接收**密钥；若对端 `request_update=1` 则回发自己的 KeyUpdate |

**关键坑（真实 bug）**：KeyUpdate 属于**握手消息命名空间**，记录的内层内容类型必须是
`22 (handshake)`。首版误用 `23 (application_data)`，openssl 直接把那 5 字节当 HTTP 数据处理，
随后发 fatal alert，客户端读到 `no_data`。改为 22 后正常。

## 2. 证据

`tests/tls13` → **19/19**，新增用例（真实互操作）：
- 客户端握手完成后发送 `KeyUpdate(request_update=1)`（`keyupdate_rc=0`）；
- 服务器（`openssl s_server`）先发 2× NewSessionTicket，再发**自己的 KeyUpdate**；
- 客户端处理该 KeyUpdate、前进接收密钥，随后用**新密钥**成功解密 `HTTP/1.0 200 ok`。

调试轨迹（已记录在提交信息中）：`ctype=22 mt=4`（两票）→ `ctype=22 mt=24`（KeyUpdate）→
`ctype=23 mt=72`（'H' 开头的 HTTP 响应）。

## 3. 限制

- 只支持 1 次连续 KeyUpdate 的常规场景（未实现「更新后立即再更新」的极端序列压力测试）；
- 不做密钥材料擦除（Z 无显式 zeroize 原语），无 `KeyUpdate` 次数上限保护；
- 仍无 TLS 服务端、会话票据/0-RTT、h2-over-TLS；证书策略见 RFC-0074（无 CRL/OCSP/CT）。
