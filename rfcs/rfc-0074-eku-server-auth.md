# RFC-0074: 叶证书 EKU / serverAuth 检查

- 状态：**已实现（M3-59，2026-11-09）**
- 关联规范：§18.2
- 前置：RFC-0068/0069（链构建）、RFC-0070（路径约束）

## 1. `std/x509.z` 新增

| API | 语义 |
|---|---|
| `x509_has_eku(der, cert)` | 是否存在 `extendedKeyUsage`（OID 2.5.29.37） |
| `x509_allows_server_auth(der, cert)` | **无 EKU → true**（未限制）；有 EKU → 必须含 `serverAuth`（OID 1.3.6.1.5.5.7.3.1 = `2B 06 01 05 05 07 03 01`） |

## 2. `std/tls13_client.z` 变化

- 解析叶证书时记录 `cert_eku`（1 允许 / 0 不允许 / -1 无证书），访问器
  `client_cert_eku_ok()`；
- **严格模式新增条件**：`cert_eku == 1`，否则拒绝（`err=5`）。
  这挡住「拿客户端证书或其它用途证书冒充服务器」的情况。

## 3. 证据

- `./z test std/x509.z` → **12 passed**（新增 1 条，openssl 现场生成）：
  - `serverAuth` 证书：有 EKU 且允许服务器认证；
  - `clientAuth` 证书：有 EKU 但**不允许**服务器认证；
  - 根证书（无 EKU）：`has_eku == false` 且 `allows_server_auth == true`（未限制）。
- `tests/tls13` → **18/18**（新增 2 条真实互操作）：
  - `clientAuth`-only 叶证书 → 严格模式**拒绝**（exit 1、`fail=5`）；
  - `serverAuth` 叶证书 → 通过（`cert_eku=1` + `cert_chain=1` + `cert_verify=1` + `HTTP 200`）；
  - 原有 3x 握手用例也新增了 `cert_eku=1` 断言。

## 4. 现状与限制

配合 RFC-0070（CA 约束）与 RFC-0073（ECDSA/RSA 双算法验签），钉住信任锚时客户端的严格模式现在检查：
主机名、有效期、CertificateVerify 签名、链条签名、CA 约束（BasicConstraints/KeyUsage/pathLen）、
**EKU serverAuth**。

仍未实现（M4）：内置公共 CA 根集合、`secp384r1`/`rsa_pss_pss_sha256`/SHA-1/384/512、
name constraints/policy 处理、CRL/OCSP 吊销、Certificate Transparency、非恒定时间标量乘、
TLS 服务端、会话票据/0-RTT、KeyUpdate 消息收发、h2-over-TLS。
