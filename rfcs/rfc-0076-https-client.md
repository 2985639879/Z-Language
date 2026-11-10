# RFC-0076: HTTPS 客户端（`std.http_client.https_get*`）

- 状态：**已实现（M3-61，2026-11-09）**
- 关联规范：§10.2（HTTP 客户端 TLS）、§18.2
- 前置：RFC-0063..0075（TLS 1.3 客户端、证书校验、密钥更新）

## 1. 实现

`std/http_client.z` 新增（复用既有请求构造/响应读取逻辑）：

| API | 说明 |
|---|---|
| `https_request(method, host, port, path, headers, body, trust, buf, cap) -> !usize` | TLS 1.3 严格握手后发送请求并读取响应；`trust` 为空则用宿主系统 CA bundle |
| `https_get(host, port, path, buf, cap)` | GET + 系统 CA bundle |
| `https_get_with_trust(host, port, path, trust, buf, cap)` | GET + 显式信任锚（PEM bundle 或单张 DER） |

握手失败（证书/主机名/链/EKU 任一不通过）→ `error.io`；不做隐式降级、不会跳过校验。

顺带统一了 `zrt_net_*` extern 归属：`std/net.z` 里的四个函数改为 `pub extern`，
`std/tls13_client.z` 删除自己的重复声明改用 `net.zrt_net_*`（此前二者在同一程序里会
「duplicate function definition」）。

## 2. 证据

`tests/tls13` → **20/20**，新增用例：
- 构建 `tests/tls13/https_get.z`（调用 `std.http_client.https_get_with_trust`）；
- 对 `openssl s_server -tls1_3`（RSA 根签发的 serverAuth 叶证书）发起 HTTPS GET，
  客户端只钉 RSA 根 PEM → 打印 `status_line=HTTP/1.0 200 ok`（exit 0）。

## 3. 限制

- 仅 HTTP/1.1 明文请求构造 + 响应读取（无 HTTP/2 over TLS、无重定向跟随、无 cookie 管理）；
- `https_get` 用系统 CA bundle，因此**只有 ECDSA 或由 RSA 根签发且链路可验证的站点**才能通过
  （RSA 根 + RSA 叶或 ECDSA 叶均已支持）；
- 无连接复用/连接池（每次请求重新握手）；
- 无 CRL/OCSP/CT 检查（见 RFC-0074）。
