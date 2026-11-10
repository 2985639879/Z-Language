# RFC-0068: 证书链验证（信任锚）+ 客户端 `tls13_connect_trusted`

- 状态：**已实现（M3-53，2026-11-09）**
- 关联规范：§18.2（传输安全/证书校验）
- 前置：RFC-0062/0064/0066（X.509 解析、主机名/有效期、签名字节范围）、RFC-0067（P-256 验签）

## 1. `std/x509.z` 新增

| API | 语义 |
|---|---|
| `x509_issuer_range` / `x509_subject_range` | TBSCertificate 中 issuer / subject 字段的**完整 DER 编码范围** |
| `x509_verify_issued_by(leaf, leaf_len, issuer, issuer_len, now_secs) -> i32` | 用信任锚验证 leaf 的签发关系 |

检查顺序与返回码：
1. `leaf.issuer` 与 `issuer.subject` **DER 精确相等** → 否则 `X509_CHAIN_NAME_MISMATCH (-1)`；
2. 信任锚在 `now_secs` 有效 → 否则 `X509_CHAIN_EXPIRED (-3)`；
3. 签名算法必须是 `ecdsa-with-SHA256`（OID `2A 86 48 CE 3D 04 03 02`）→ 否则
   `X509_CHAIN_UNSUPPORTED_ALG (-2)`；
4. 信任锚公钥必须是 EC P-256 未压缩点 → 否则 `X509_CHAIN_NOT_EC (-4)`；
5. `SHA256(leaf.tbsCertificate)` + leaf 签名（DER ECDSA-Sig-Value）用信任锚公钥验签 →
   通过 `X509_CHAIN_OK (1)`，失败 `X509_CHAIN_BAD_SIG (0)`。

## 2. `std/tls13_client.z` 新增

- `tls13_connect_trusted(host, port, trust_der, trust_len)`：与严格模式相同的全部检查
  **加上** `cert_chain == X509_CHAIN_OK`，任一不满足 → 拒绝（`err=5`）；
- `Conn.cert_chain` + `client_cert_chain()`（1 通过 / 0 签名不符 / -1 名称不匹配 /
  -3 签发者过期 / -4 非 EC / -2 未提供信任锚）；
- 失败返回的 Conn 会带上 `cert_host/cert_time/cert_verify/cert_chain`，便于诊断。
- 实现细节修复：叶证书此前用 `hbuf` 内的偏移保存，而 `hbuf` 会随着握手推进被 memmove，
  导致链验证读到被移动过的字节（链验证恒为 `BAD_SIG`）。现改为在收到 Certificate 时
  **拷贝到独立缓冲**（8 KiB 上限）后再验证。

## 3. 证据

- `./z test std/x509.z` → **8 passed**（新增 1 条链验证，使用 openssl 生成的 CA + 叶证书，
  生成命令写在测试注释里）：
  - 正确 CA → `X509_CHAIN_OK`；
  - 用叶证书自身当锚 → `NAME_MISMATCH`；
  - 篡改叶证书签名 1 bit → `BAD_SIG`；
  - 锚证书过期 → `EXPIRED`。
- `tests/tls13` → **10/10**（新增两条真实互操作）：
  - `openssl s_server` 用 CA 签发的叶证书，客户端以 `ca.der` 为信任锚 →
    `cert_chain=1 cert_verify=1 cert_host=1 cert_time=1` + `HTTP/1.0 200 ok`（exit 0）；
  - 用叶证书自己当锚 → **被拒绝**（exit 1、`fail=5`，`cert_chain=-1`）。

## 4. 现状的安全含义与限制

现在客户端能够**用钉住的信任锚做真实的证书校验**（名称 + 有效期 + 验签 + 签发者签名），
在没有该域名有效证书的情况下攻击者无法通过 `tls13_connect_trusted`。因此**自签/私有 CA 场景
（内网、测试、钉住指纹）已经可用**。

仍未实现（M4）：
- **系统级信任存储**：不内置公共 CA 根证书集合，也不做多级链构建、路径长度/BasicConstraints/
  EKU 校验、CRL/OCSP 吊销检查 → 面向公网 HTTPS 仍不能"开箱即用"；
- 签名算法仅 `ecdsa_secp256r1_sha256`（RSA PKCS#1/PSS、secp384r1 未实现）；
- 无 TLS 服务端、无会话票据/0-RTT、KeyUpdate 仅原语。
