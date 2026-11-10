# RFC-0064: 证书主机名/有效期检查 + 严格模式（§18.2）

- 状态：**已实现（M3-49，2026-11-09）**
- 关联规范：§18.2（传输安全/证书校验）、§10.2（HTTPS 客户端）
- 前置：RFC-0062（X.509 结构解析）、RFC-0063（TLS 1.3 客户端握手）

## 1. `std/x509.z` 新增

| API | 语义 |
|---|---|
| `x509_hostname_matches(der, cert, host) -> i32` | 1 = 命中、0 = 不命中、-1 = 证书既无 SAN 也无 CN。SAN 优先（RFC 6125：有 SAN 时忽略 CN）；支持 RFC 6125 的**单层通配符** `*.example.test`（仅匹配恰好一层标签，`a.b.example.test` 不命中）；ASCII 大小写不敏感 |
| `x509_valid_at(cert, unix_secs) -> bool` | `notBefore <= secs <= notAfter`（边界含端点） |
| `x509_extensions_body(der, cert) -> ExtRange` | `[3] extensions` 的内容范围（供 SAN 遍历） |

## 2. `std/tls13_client.z` 新增

- 握手过程中收到 **Certificate**（handshake type 11）时解析首个证书：
  `certificate_request_context<0..255>` → `CertificateEntry list<0..2^24-1>` → 首条
  `cert_data<1..2^24-1>`，交给 `x509_parse` 做结构解析；
- 记录两项事实：`cert_host`（1/0/-1）与 `cert_time`（1 有效 / 0 过期），通过
  `client_cert_seen()` / `client_cert_hostname()` / `client_cert_time_ok()` 暴露；
- **严格模式** `tls13_connect_strict(host, port)`：若未收到证书、主机名不匹配或已过期 →
  拒绝连接并返回 `err=5`。`tls13_connect_mode_public(host, port, strict)` 供测试显式选择。
- 非严格模式**只报告不拒绝**（保持兼容：某些场景需要连自签测试服务器）。

## 3. 证据

- `./z test std/x509.z` → **6 passed**（新增 3 条，使用 openssl 真实证书）：
  - 精确 SAN 命中 `example.test` / `alt.example.test`，`evil.test` 不命中；
  - 通配符证书（SAN `*.wild.example.test` + `wild.example.test`）：`a.wild.example.test` 命中、
    `a.b.wild.example.test` **不命中**（单层限制）、`a.wild.evil.test` 不命中；
  - 有效期窗口：`notBefore`/`notAfter` 边界内为 true，边界外 1 秒为 false。
- `tests/tls13/run.sh` → **7/7**：
  1. 构建客户端；2. 3 次握手 + HTTP/1.0 200 + `cert_seen=1 cert_host=1 cert_time=1`；
  3. 3 次输出一致；4. 「证书是 example.test 而访问 localhost」→ `cert_host=0`（握手仍完成，
     因为非严格模式只报告）；5. **严格模式拒绝该不匹配服务器**（exit 1、`fail=5`）；
  6. 严格模式接受匹配服务器；7. 非 TLS 端点拒绝（exit 1、`fail=2`）。

## 4. 限制（M4，必须知道）

- **仍然没有签名校验**：`x509` 不验证 CertificateVerify/证书链签名，也没有信任锚，
  因此**主机名 + 有效期通过 ≠ 证书可信**（攻击者可自制一张 SAN=你的域名 的证书）。
  所以：本项目 TLS 客户端**尚不可用于生产**；严格模式只能挡住"证书明显属于别人/已过期"。
- 未实现：证书链构建与信任锚、CRL/OCSP、ALPN、会话票据/0-RTT、KeyUpdate 收发、
  secp256r1、TLS 服务端。

## 5. 门禁

- `zig build test` rc=0；run.sh **49/49 + 71/71**；`./z test std` 48；tests/tls13 **7/7**；
  fmt / docs / lint / coverage / code_size 全绿（数字见提交信息）。
