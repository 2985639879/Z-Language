# RFC-0073: TLS 1.3 RSA CertificateVerify 打通（全 RSA 路径可用）

- 状态：**已实现（M3-58，2026-11-09）**
- 关联规范：§18.2
- 前置：RFC-0071（RSA v1.5 验签）、RFC-0072（RSA-PSS 原语）

## 1. 问题与修复

RFC-0072 已实现 PSS 原语并有真实签名单测，但 TLS 握手实测 `cert_verify=0`。逐层排查
（打印 CV 头字段、spki 长度、算法号）定位到**代码顺序 bug**：

`verify_certificate_verify` 中「**先**按 DER 解析 ECDSA 签名（`x509_ecdsa_sig_split`）」，
而 RSA-PSS 的签名是**裸 256 字节**，DER 解析必然失败并在 `es.ok == false` 处 `return 0`——
于是 PSS 分支永远执行不到。

修复：把 `if (alg == 0x0804) { … rsa_verify_pss_sha256 … }` 分支**移到 DER 解析之前**。
修复后：`cert_chain=1`、`cert_verify=1`、`HTTP/1.0 200 ok`。

## 2. 证据

`tests/tls13` → **16/16**，新增用例（真实互操作）：
- **RSA CA 2048 + RSA 叶 2048**，`openssl s_server -tls1_3`：
  客户端只钉 RSA 根 PEM → `cert_chain=1`（链签名 v1.5）、`cert_verify=1`
  （CertificateVerify 为 `rsa_pss_rsae_sha256`）、`HTTP/1.0 200 ok`。

同时保留此前用例（ECDSA 根/叶、RSA 根签 ECDSA 叶、3 级链、ALPN、主机名不匹配、
严格模式接受/拒绝、非 TLS 端点拒绝、PEM bundle 与系统 bundle 解码）。

## 3. 现状（安全含义）

- 证书链签名：ECDSA-SHA256 与 RSA PKCS#1 v1.5 均可验证；
- 握手 CertificateVerify：`ecdsa_secp256r1_sha256` 与 `rsa_pss_rsae_sha256` 均可验证；
- 因此**钉住信任锚（PEM/DER/系统 bundle）时，ECDSA 与 RSA 服务器都能通过完整校验**，
  这是公网 HTTPS 的密码学前提。

## 4. 仍未实现（M4）

- 系统内**不内置公共 CA 根集合**（需调用方传 bundle，例如系统
  `/etc/ssl/certs/ca-certificates.crt`，已支持读取）；
- `secp384r1`、`rsa_pss_pss_sha256`（PSS 密钥证书）、SHA-1/384/512；
- EKU/叶证书用途检查、BasicConstraints 之外的路径策略、CRL/OCSP、CT；
- 标量乘非恒定时间；无 TLS 服务端、会话票据/0-RTT、KeyUpdate 消息收发、h2-over-TLS。
