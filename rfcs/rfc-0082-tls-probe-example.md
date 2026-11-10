# RFC-0082: `examples/tls_probe.z`（把 TLS 栈暴露成可用的探测工具）

- 状态：**已实现（M3-68，2026-11-09）**
- 关联规范：§18.2
- 前置：RFC-0063..0081（TLS 1.3 客户端、证书策略、KeyUpdate、close_notify）

## 1. 内容

`examples/tls_probe.z`：一条命令就能看到 TLS 连接的协商结果与**证书校验事实**。

```
./z run examples/tls_probe.z <host> <port> [trust.pem]
```

- 不给 `trust.pem` → 使用宿主系统 CA bundle（`tls13_connect_system`，严格校验）；
- 给了 `trust.pem`（PEM bundle 或单张 DER）→ 作为信任锚（`tls13_connect_trusted`）；
- 输出：`cipher` / `alpn` / `cert_seen` / `cert_hostname` / `cert_valid_now` /
  `cert_eku_server_auth` / `cert_chain` / `cert_verify` / `cert_revoked`，最后
  `close`（发送 close_notify）并打印 `closed`。

价值：TLS 栈此前只能通过 `tests/tls13` 的测试程序调用；这个示例给出了**普通用户可复现**的入口，
也把「哪些证书校验通过/未通过」变成可读输出（便于排障与验证）。

## 2. 证据

```
$ /tmp/tlsprobe localhost 8671 /tmp/crl/ca.pem
cipher=4865
alpn=
cert_seen=1
cert_hostname=1
cert_valid_now=1
cert_eku_server_auth=1
cert_chain=1
cert_verify=1
cert_revoked=-1
closed
```

（本地 `openssl s_server -tls1_3` + 私有 CA 签发的 serverAuth 叶证书；`cert_revoked=-1` 表示
未提供 CRL，因此吊销状态未知 —— 与 RFC-0077 的语义一致。）

## 3. 限制

- 只做一次握手 + 打印事实，不发送应用数据（HTTP 请用 `std.http_client.https_get*`）；
- 受证书策略限制（无内置公共 CA 根时的公网站点、RSA-PSS 之外的算法等见 RFC-0074/0079）；
- 仍无 TLS 服务端、会话票据/0-RTT、h2-over-TLS。
